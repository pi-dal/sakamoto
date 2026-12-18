package com.pidal.sakamoto.runtime

import android.content.Context
import android.content.ContextWrapper
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.UUID

class ConfigRepositoryRevisionTest {

    @get:Rule
    val temp = TemporaryFolder()

    private fun testContext(filesDir: File): Context = object : ContextWrapper(null) {
        override fun getFilesDir(): File = filesDir
    }

    private fun sampleConfig(rulePaths: List<String>): String {
        val ruleSets = rulePaths.mapIndexed { idx, path ->
            """{"type":"local","tag":"rs-$idx","format":"binary","path":"$path"}"""
        }.joinToString(",")
        return """
            {
              "log": {"level": "warn"},
              "outbounds": [
                {"type": "direct", "tag": "direct"},
                {"type": "vless", "tag": "fixture-node", "server": "192.0.2.1", "server_port": 443, "uuid": "00000000-0000-0000-0000-000000000001"}
              ],
              "route": {
                "final": "direct",
                "rule_set": [$ruleSets],
                "rules": [{"domain": ["route.example"], "action": "route", "outbound": "direct"}]
              }
            }
        """.trimIndent()
    }

    @Test
    fun sourceOnlyEditsDoNotDuplicateSrsFilesAndRetainReferencedRules() {
        val filesDir = temp.newFolder("files")
        val ctx = testContext(filesDir)

        val rev0 = UUID.randomUUID().toString()
        val rev0Dir = ConfigRepository.packageDirectory(ctx, rev0)
        val importsDir = File(rev0Dir, "imports/local").apply { mkdirs() }
        File(importsDir, "nodes.txt").writeText("vless://00000000-0000-0000-0000-000000000001@192.0.2.1:443#node0\n")
        File(importsDir, "main.conf").writeText("[General]\n[Rule]\nDOMAIN,route.example,DIRECT\n")

        val rulesDir = File(rev0Dir, "rules").apply { mkdirs() }
        val geoipBytes = byteArrayOf(0x53, 0x52, 0x53, 0x01, 0x10, 0x20)
        val geositeBytes = byteArrayOf(0x53, 0x52, 0x53, 0x02, 0x30, 0x40)
        val geoipFile = File(rulesDir, "geoip-cn.srs").apply { writeBytes(geoipBytes) }
        val geositeFile = File(rulesDir, "geosite-cn.srs").apply { writeBytes(geositeBytes) }

        val generated = sampleConfig(listOf(geoipFile.absolutePath, geositeFile.absolutePath))
        val initial = ConfigRepository.StagedConfig(
            generatedContent = generated,
            sourceConfName = "main.conf",
            sourceConfPath = "main.conf",
            sourceConfContent = "[General]\n[Rule]\nDOMAIN,route.example,DIRECT\n",
            nodes = listOf("vless://00000000-0000-0000-0000-000000000001@192.0.2.1:443#node0"),
            packageRevision = rev0,
            confirmedRevision = rev0,
            routeSourceVersion = 1,
        )
        ConfigRepository.save(ctx, initial)

        var current = ConfigRepository.load(ctx)
        assertEquals(rev0, current.packageRevision)

        val intermediateRevisions = mutableListOf<String>()
        repeat(3) { editIndex ->
            val updatedNodes = "vless://00000000-0000-0000-0000-000000000002@198.51.100.1:443#node$editIndex\n"
            ConfigRepository.saveSourceRevision(
                context = ctx,
                expected = current,
                candidate = current.copy(
                    sourceNeedsGenerate = true,
                    nodes = listOf(updatedNodes.trim()),
                ),
                sources = mapOf("nodes.txt" to updatedNodes),
            )
            current = ConfigRepository.load(ctx)
            if (editIndex < 2) intermediateRevisions += current.packageRevision
            assertFalse(
                "Source-only revision ${current.packageRevision} must not copy rules/ directory",
                File(ConfigRepository.packageDirectory(ctx, current.packageRevision), "rules").exists(),
            )
        }

        ConfigRepository.prunePackageRevisions(ctx)

        // Only the original .srs files should exist under package-revisions (zero duplication).
        val revisionsRoot = File(filesDir, "package-revisions")
        val allSrs = revisionsRoot.walkTopDown().filter { it.isFile && it.extension == "srs" }.toList()
        assertEquals("Expected exactly the 2 original .srs files without copies", 2, allSrs.size)
        assertTrue(geoipFile.isFile)
        assertTrue(geositeFile.isFile)
        assertArrayEquals(geoipBytes, geoipFile.readBytes())
        assertArrayEquals(geositeBytes, geositeFile.readBytes())

        // Intermediate unreferenced revisions must be pruned; current & rules-bearing rev0 remain.
        for (stale in intermediateRevisions) {
            assertFalse("Stale revision $stale should be pruned", ConfigRepository.packageDirectory(ctx, stale).exists())
        }
        assertTrue(ConfigRepository.packageDirectory(ctx, current.packageRevision).isDirectory)

        // Compiled rules helper still locates the active .srs files after source-only edits.
        assertEquals(
            listOf("geoip-cn.srs", "geosite-cn.srs"),
            ConfigRepository.compiledRuleFiles(ctx, current).map { it.name }.sorted(),
        )

        val latestNodes = File(ConfigRepository.packageDirectory(ctx, current.packageRevision), "imports/local/nodes.txt")
        assertTrue(latestNodes.readText().contains("198.51.100.1"))
        assertTrue(current.generatedContent.contains(geoipFile.absolutePath))
        assertTrue(current.generatedContent.contains(geositeFile.absolutePath))
    }

    @Test
    fun prunePackageRevisionsNeverDeletesReferencedRulesOrPointerTargets() {
        val filesDir = temp.newFolder("files")
        val ctx = testContext(filesDir)

        val rulesOwnerRev = UUID.randomUUID().toString()
        val activeRev = UUID.randomUUID().toString()
        val rollbackRev = UUID.randomUUID().toString()
        val pendingRev = UUID.randomUUID().toString()
        val currentRev = UUID.randomUUID().toString()
        val orphanRev = UUID.randomUUID().toString()

        val ownerSrs = File(ConfigRepository.packageDirectory(ctx, rulesOwnerRev), "rules/geoip.srs").apply {
            parentFile!!.mkdirs()
            writeBytes(byteArrayOf(1, 2, 3))
        }
        val activeSrs = File(ConfigRepository.packageDirectory(ctx, activeRev), "rules/active.srs").apply {
            parentFile!!.mkdirs()
            writeBytes(byteArrayOf(4, 5, 6))
        }
        val rollbackSrs = File(ConfigRepository.packageDirectory(ctx, rollbackRev), "rules/rollback.srs").apply {
            parentFile!!.mkdirs()
            writeBytes(byteArrayOf(7, 8, 9))
        }
        val pendingSrs = File(ConfigRepository.packageDirectory(ctx, pendingRev), "rules/pending.srs").apply {
            parentFile!!.mkdirs()
            writeBytes(byteArrayOf(10, 11, 12))
        }
        File(ConfigRepository.packageDirectory(ctx, currentRev), "imports/local").mkdirs()
        File(ConfigRepository.packageDirectory(ctx, orphanRev), "rules/orphan.srs").apply {
            parentFile!!.mkdirs()
            writeBytes(byteArrayOf(99))
        }

        // Write pointer files in different supported formats (bare UUID, relative path, rules path).
        File(filesDir, "active-package.txt").writeText("$activeRev\n")
        File(filesDir, "rollback-package.txt").writeText("package-revisions/$rollbackRev\n")
        File(filesDir, "pending-package.txt").writeText("${ConfigRepository.packageDirectory(ctx, pendingRev).absolutePath}/rules\n")

        // Note: confirmedRevision intentionally points to currentRev, NOT rulesOwnerRev,
        // so rulesOwnerRev is protected ONLY by generatedContent!
        ConfigRepository.save(
            ctx,
            ConfigRepository.StagedConfig(
                generatedContent = sampleConfig(listOf(ownerSrs.absolutePath)),
                packageRevision = currentRev,
                confirmedRevision = currentRev,
                routeSourceVersion = 1,
            ),
        )

        ConfigRepository.prunePackageRevisions(ctx)

        assertTrue("generatedContent rules owner must survive pruning", ownerSrs.isFile)
        assertTrue("active-package.txt target must survive pruning", activeSrs.isFile)
        assertTrue("rollback-package.txt target must survive pruning", rollbackSrs.isFile)
        assertTrue("pending-package.txt target must survive pruning", pendingSrs.isFile)
        assertTrue("current packageRevision must survive pruning", ConfigRepository.packageDirectory(ctx, currentRev).isDirectory)
        assertFalse("unreferenced orphan revision must be deleted", ConfigRepository.packageDirectory(ctx, orphanRev).exists())
    }

    @Test
    fun saveSourceRevisionFailureCleansUpStagingAndPreservesExistingRules() {
        val filesDir = temp.newFolder("files")
        val ctx = testContext(filesDir)

        val rev0 = UUID.randomUUID().toString()
        val rev0Dir = ConfigRepository.packageDirectory(ctx, rev0)
        File(rev0Dir, "imports/local").mkdirs()
        File(rev0Dir, "imports/local/nodes.txt").writeText("vless://00000000-0000-0000-0000-000000000001@192.0.2.1:443#node0\n")
        val srs = File(rev0Dir, "rules/geoip.srs").apply {
            parentFile!!.mkdirs()
            writeBytes(byteArrayOf(1, 2, 3, 4))
        }
        val initial = ConfigRepository.StagedConfig(
            generatedContent = sampleConfig(listOf(srs.absolutePath)),
            packageRevision = rev0,
            confirmedRevision = rev0,
            routeSourceVersion = 1,
        )
        ConfigRepository.save(ctx, initial)
        val loaded = ConfigRepository.load(ctx)

        var threw = false
        try {
            ConfigRepository.saveSourceRevision(
                context = ctx,
                expected = loaded,
                candidate = loaded.copy(sourceNeedsGenerate = true),
                sources = mapOf("nodes.txt" to "vless://00000000-0000-0000-0000-000000000002@203.0.113.1:443#bad\n"),
                beforeCommit = { error("simulated disk failure") },
            )
        } catch (_: IllegalStateException) {
            threw = true
        }
        assertTrue(threw)
        assertEquals(setOf(rev0), File(filesDir, "package-revisions").list()!!.toSet())
        assertTrue(srs.isFile)
    }
}
