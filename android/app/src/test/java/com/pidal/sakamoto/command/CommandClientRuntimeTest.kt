package com.pidal.sakamoto.command

import com.pidal.sakamoto.runtime.ConfigRepository
import com.pidal.sakamoto.runtime.TailscalePingOutcome
import com.pidal.sakamoto.runtime.TailscaleRuntime
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

@OptIn(ExperimentalCoroutinesApi::class)
class CommandClientRuntimeTest {

    @Before
    fun setUp() {
        CommandClientRuntime.resetForTesting()
        CommandClientRuntime.observerConnector = { _, _, _ -> }
        TailscaleRuntime.reset()
    }

    @After
    fun tearDown() {
        CommandClientRuntime.resetForTesting()
        TailscaleRuntime.reset()
    }

    @Test
    fun reactiveFlowsEmitStatusGroupsAndConnectionsAndResetOnHideOrStop() = runBlocking {
        CommandClientRuntime.setConnectedForTesting(true)
        CommandClientRuntime.setDataVisible(true)

        val snapshot = CommandClientRuntime.TrafficSnapshot(
            connectionsIn = 4,
            connectionsOut = 7,
            uplink = 2048L,
            downlink = 8192L,
        )
        CommandClientRuntime.publishStatusSnapshotForTesting(snapshot)
        assertEquals(snapshot, CommandClientRuntime.statusFlow.value)

        val groups = listOf(
            ConfigRepository.Group("MainProxy", "selector", true, "NodeA", emptyList()),
            ConfigRepository.Group("OthersAuto", "urltest", false, "NodeB", emptyList()),
        )
        CommandClientRuntime.publishGroupsForTesting(groups)
        assertEquals("MainProxy · OthersAuto", CommandClientRuntime.groupsSummaryFlow.value)
        assertEquals("MainProxy · OthersAuto", CommandClientRuntime.lastGroupsSummary)

        val rows = listOf(
            CommandClientRuntime.ConnectionRow(
                id = "c1",
                name = "app.example",
                source = "192.0.2.10:1234",
                destination = "198.51.100.1:443",
                outbound = "MainProxy",
                rule = "domain_suffix:example",
                closed = false,
            ),
        )
        val tracker = FakeConnectionTracker()
        CommandClientRuntime.trackerFactory = { tracker }
        CommandClientRuntime.connectionCoalesceMillis = 20L
        CommandClientRuntime.enqueueConnectionBatchForTesting(
            data = true,
            learning = false,
            batch = FakeConnectionBatch(rows),
        )

        val emitted = withTimeout(1000) {
            CommandClientRuntime.connectionsFlow.firstNonEmpty()
        }
        assertEquals(rows, emitted)
        assertEquals(rows, CommandClientRuntime.connections)

        // Hiding Data clears status & connections immediately while preserving groups.
        CommandClientRuntime.setDataVisible(false)
        assertNull(CommandClientRuntime.statusFlow.value)
        assertTrue(CommandClientRuntime.connectionsFlow.value.isEmpty())
        assertTrue(CommandClientRuntime.connections.isEmpty())
        assertEquals("MainProxy · OthersAuto", CommandClientRuntime.groupsSummaryFlow.value)

        // Stopping clears groups summary as well.
        CommandClientRuntime.stop()
        assertEquals("", CommandClientRuntime.groupsSummaryFlow.value)
        assertEquals("", CommandClientRuntime.lastGroupsSummary)
        assertFalse(CommandClientRuntime.channelConnected.value)
    }

    @Test
    fun highFrequencyConnectionBurstsAreCoalesced() = runBlocking {
        CommandClientRuntime.setConnectedForTesting(true)
        CommandClientRuntime.setDataVisible(true)
        CommandClientRuntime.connectionCoalesceMillis = 150L

        val tracker = FakeConnectionTracker()
        CommandClientRuntime.trackerFactory = { tracker }

        val emissions = mutableListOf<List<CommandClientRuntime.ConnectionRow>>()
        val collector = launch(Dispatchers.Default) {
            CommandClientRuntime.connectionsFlow.collect { list ->
                if (list.isNotEmpty()) synchronized(emissions) { emissions.add(list) }
            }
        }

        try {
            repeat(25) { index ->
                val row = CommandClientRuntime.ConnectionRow(
                    id = "conn-$index",
                    name = "host-$index.example",
                    source = "192.0.2.10:${1000 + index}",
                    destination = "203.0.113.1:443",
                    outbound = "MainProxy",
                    rule = "final",
                    closed = false,
                )
                CommandClientRuntime.enqueueConnectionBatchForTesting(
                    data = true,
                    learning = false,
                    batch = FakeConnectionBatch(listOf(row)),
                )
            }

            withTimeout(2000) {
                while (synchronized(emissions) { emissions.lastOrNull()?.size ?: 0 } < 25) {
                    kotlinx.coroutines.delay(20)
                }
            }
            // Wait slightly past another coalesce window to ensure no trailing duplicate floods.
            kotlinx.coroutines.delay(200)

            assertEquals("All 25 event batches must be applied in order", 25, tracker.appliedCount.get())
            assertTrue("snapshotRows (sortByDate) should be coalesced to <= 2 calls, got ${tracker.snapshotCount.get()}", tracker.snapshotCount.get() <= 2)
            assertTrue("UI StateFlow emissions should be coalesced to <= 2, got ${synchronized(emissions) { emissions.size }}", synchronized(emissions) { emissions.size } <= 2)
        } finally {
            collector.cancel()
        }
    }

    @Test
    fun slowExperimentIntakeDoesNotBlockUiOrRuntimeLock() = runBlocking {
        CommandClientRuntime.setConnectedForTesting(true)
        CommandClientRuntime.setDataVisible(true)
        CommandClientRuntime.connectionCoalesceMillis = 20L

        val enteredExperiment = CountDownLatch(1)
        val releaseExperiment = CountDownLatch(1)
        val tracker = FakeConnectionTracker()
        CommandClientRuntime.trackerFactory = { tracker }

        CommandClientRuntime.enqueueConnectionBatchForTesting(
            data = true,
            learning = true,
            batch = object : CommandClientRuntime.ConnectionBatch {
                override fun forwardToExperiment() {
                    enteredExperiment.countDown()
                    releaseExperiment.await(5, TimeUnit.SECONDS)
                }

                override fun applyTo(t: CommandClientRuntime.ConnectionTracker) {
                    t.apply(FakeConnectionBatch(listOf(
                        CommandClientRuntime.ConnectionRow("c1", "slow.example", "192.0.2.1:10", "198.51.100.1:443", "direct", "final", false),
                    )))
                }
            },
        )

        assertTrue("Intake worker must enter experiment callback", enteredExperiment.await(2, TimeUnit.SECONDS))

        // While ExperimentRuntime intake is blocked, UI operations acquiring synchronized(CommandClientRuntime) must NOT block!
        val uiOps = async(Dispatchers.Default) {
            CommandClientRuntime.setDataVisible(false)
            CommandClientRuntime.setDataVisible(true)
            CommandClientRuntime.stop()
        }
        withTimeout(400) {
            uiOps.await()
        }

        releaseExperiment.countDown()
    }

    @Test
    fun slowLogObserverDoesNotBlockUiCallsOrSnapshotSort() = runBlocking {
        CommandClientRuntime.setConnectedForTesting(true)
        CommandClientRuntime.setDataVisible(true)

        val enteredLog = CountDownLatch(1)
        val releaseLog = CountDownLatch(1)
        CommandClientRuntime.logObserver = { _ ->
            enteredLog.countDown()
            releaseLog.await(5, TimeUnit.SECONDS)
        }

        CommandClientRuntime.enqueueLogsForTesting(listOf("dial tcp 192.0.2.1:443: i/o timeout"))
        assertTrue("Intake worker must enter logObserver", enteredLog.await(2, TimeUnit.SECONDS))

        val uiOps = async(Dispatchers.Default) {
            CommandClientRuntime.setDataVisible(false)
            CommandClientRuntime.setDataVisible(true)
            CommandClientRuntime.stop()
        }
        withTimeout(400) {
            uiOps.await()
        }

        releaseLog.countDown()
    }

    @Test
    fun slowTrackerSnapshotSortDoesNotBlockUiCalls() = runBlocking {
        CommandClientRuntime.setConnectedForTesting(true)
        CommandClientRuntime.setDataVisible(true)
        CommandClientRuntime.connectionCoalesceMillis = 10L

        val enteredSnapshot = CountDownLatch(1)
        val releaseSnapshot = CountDownLatch(1)
        CommandClientRuntime.trackerFactory = {
            object : CommandClientRuntime.ConnectionTracker {
                override fun apply(batch: CommandClientRuntime.ConnectionBatch) {}
                override fun snapshotRows(limit: Int): List<CommandClientRuntime.ConnectionRow> {
                    enteredSnapshot.countDown()
                    releaseSnapshot.await(5, TimeUnit.SECONDS)
                    return emptyList()
                }
            }
        }

        CommandClientRuntime.enqueueConnectionBatchForTesting(
            data = true,
            learning = false,
            batch = object : CommandClientRuntime.ConnectionBatch {
                override fun forwardToExperiment() {}
                override fun applyTo(tracker: CommandClientRuntime.ConnectionTracker) {
                    tracker.apply(this)
                }
            },
        )
        assertTrue("Intake flush must enter snapshotRows", enteredSnapshot.await(2, TimeUnit.SECONDS))

        val uiOps = async(Dispatchers.Default) {
            CommandClientRuntime.setDataVisible(false)
            CommandClientRuntime.stop()
        }
        withTimeout(400) {
            uiOps.await()
        }

        releaseSnapshot.countDown()
    }

    @Test
    fun startTailscalePingWakesImmediatelyOnResultAndErrorAndClosesSession() = runBlocking {
        CommandClientRuntime.setConnectedForTesting(true)

        val closeLatch = CountDownLatch(1)
        val closed = AtomicBoolean(false)
        val pingClient = object : CommandClientRuntime.PingClient {
            override fun startPing(
                endpointTag: String,
                peerIP: String,
                callbacks: CommandClientRuntime.TailscalePingCallbacks,
            ): CommandClientRuntime.PingSessionHandle {
                Thread {
                    Thread.sleep(30)
                    callbacks.onPingResult(
                        TailscalePingOutcome(
                            latencyMs = 14.5,
                            direct = true,
                            endpoint = "192.0.2.5:41641",
                            peerRelay = "",
                            derpRegionCode = "",
                            error = "",
                        ),
                    )
                }.start()
                return object : CommandClientRuntime.PingSessionHandle {
                    override fun close() {
                        closed.set(true)
                        closeLatch.countDown()
                    }
                }
            }
        }

        val startMs = System.nanoTime()
        val job = CommandClientRuntime.startTailscalePingWithClient(
            pingClient = pingClient,
            endpointTag = "tailscale",
            peerIP = "100.64.0.1",
            timeoutMillis = 5000L,
        )
        withTimeout(1000) { job.join() }
        val elapsedMs = (System.nanoTime() - startMs) / 1_000_000L

        assertTrue("Session must close immediately after ping result", closeLatch.await(200, TimeUnit.MILLISECONDS))
        assertTrue(closed.get())
        assertTrue("30ms ping must not sleep 5s (took ${elapsedMs}ms)", elapsedMs < 1000L)
        assertTrue(TailscaleRuntime.state.value.pingLines.firstOrNull()?.contains("14.5ms") == true)

        // Error path also wakes immediately and closes session.
        val errClosed = CountDownLatch(1)
        val errClient = object : CommandClientRuntime.PingClient {
            override fun startPing(
                endpointTag: String,
                peerIP: String,
                callbacks: CommandClientRuntime.TailscalePingCallbacks,
            ): CommandClientRuntime.PingSessionHandle {
                Thread {
                    Thread.sleep(20)
                    callbacks.onError("peer unreachable")
                }.start()
                return object : CommandClientRuntime.PingSessionHandle {
                    override fun close() { errClosed.countDown() }
                }
            }
        }
        val errStart = System.nanoTime()
        val errJob = CommandClientRuntime.startTailscalePingWithClient(
            pingClient = errClient,
            endpointTag = "tailscale",
            peerIP = "100.64.0.2",
            timeoutMillis = 5000L,
        )
        withTimeout(1000) { errJob.join() }
        val errElapsed = (System.nanoTime() - errStart) / 1_000_000L
        assertTrue(errClosed.await(200, TimeUnit.MILLISECONDS))
        assertTrue("20ms ping error must not sleep 5s (took ${errElapsed}ms)", errElapsed < 1000L)
        assertTrue(TailscaleRuntime.state.value.pingLines.firstOrNull()?.contains("peer unreachable") == true)

        // Timeout path still closes session cleanly.
        val timeoutClosed = CountDownLatch(1)
        val hangingClient = object : CommandClientRuntime.PingClient {
            override fun startPing(
                endpointTag: String,
                peerIP: String,
                callbacks: CommandClientRuntime.TailscalePingCallbacks,
            ): CommandClientRuntime.PingSessionHandle = object : CommandClientRuntime.PingSessionHandle {
                override fun close() { timeoutClosed.countDown() }
            }
        }
        val timeoutJob = CommandClientRuntime.startTailscalePingWithClient(
            pingClient = hangingClient,
            endpointTag = "tailscale",
            peerIP = "100.64.0.3",
            timeoutMillis = 120L,
        )
        withTimeout(1000) { timeoutJob.join() }
        assertTrue(timeoutClosed.await(200, TimeUnit.MILLISECONDS))
    }

    private suspend fun kotlinx.coroutines.flow.StateFlow<List<CommandClientRuntime.ConnectionRow>>.firstNonEmpty(): List<CommandClientRuntime.ConnectionRow> {
        val done = CompletableDeferred<List<CommandClientRuntime.ConnectionRow>>()
        coroutineScopeCollect(this, done)
        return done.await()
    }

    private suspend fun coroutineScopeCollect(
        flow: kotlinx.coroutines.flow.StateFlow<List<CommandClientRuntime.ConnectionRow>>,
        done: CompletableDeferred<List<CommandClientRuntime.ConnectionRow>>,
    ) {
        kotlinx.coroutines.coroutineScope {
            val job = launch {
                flow.collect { value ->
                    if (value.isNotEmpty()) done.complete(value)
                }
            }
            done.invokeOnCompletion { job.cancel() }
        }
    }

    private class FakeConnectionBatch(
        private val added: List<CommandClientRuntime.ConnectionRow>,
    ) : CommandClientRuntime.ConnectionBatch {
        override fun forwardToExperiment() {}
        override fun applyTo(tracker: CommandClientRuntime.ConnectionTracker) {
            (tracker as FakeConnectionTracker).rows.addAll(added)
            tracker.appliedCount.incrementAndGet()
        }
    }

    private class FakeConnectionTracker(
        initial: List<CommandClientRuntime.ConnectionRow> = emptyList(),
    ) : CommandClientRuntime.ConnectionTracker {
        val rows = initial.toMutableList()
        val appliedCount = AtomicInteger()
        val snapshotCount = AtomicInteger()

        override fun apply(batch: CommandClientRuntime.ConnectionBatch) {
            batch.applyTo(this)
        }

        override fun snapshotRows(limit: Int): List<CommandClientRuntime.ConnectionRow> {
            snapshotCount.incrementAndGet()
            return rows.take(limit).toList()
        }
    }
}
