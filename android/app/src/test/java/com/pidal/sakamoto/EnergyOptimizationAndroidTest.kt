package com.pidal.sakamoto

import com.pidal.sakamoto.bg.MockLocationService
import com.pidal.sakamoto.bg.ScreenInteractiveCoordinator
import com.pidal.sakamoto.command.CommandClientRuntime
import com.pidal.sakamoto.runtime.ConfigRepository
import com.pidal.sakamoto.runtime.ExperimentProbeLoop
import com.pidal.sakamoto.runtime.SystemStatusSurface
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

@OptIn(ExperimentalCoroutinesApi::class)
class EnergyOptimizationAndroidTest {

    @Before
    fun setUp() {
        CommandClientRuntime.resetForTesting()
        CommandClientRuntime.observerConnector = { _, _, _ -> }
    }

    @After
    fun tearDown() {
        CommandClientRuntime.resetForTesting()
    }

    @Test
    fun screenOffDetachesCommandObserverAndSuppressesIntakeUntilScreenOn() = runBlocking {
        val attachments = CopyOnWriteArrayList<Pair<Boolean, Boolean>>()
        val expectedPair = AtomicReference(true to true)
        val latch = AtomicReference(CountDownLatch(1))
        CommandClientRuntime.observerConnector = { _, data, learning ->
            val pair = data to learning
            attachments.add(pair)
            if (pair == expectedPair.get()) {
                latch.get().countDown()
            }
        }

        CommandClientRuntime.setConnectedForTesting(true)
        CommandClientRuntime.publishGroupsForTesting(
            listOf(ConfigRepository.Group("MainProxy", "selector", true, "NodeA", emptyList())),
        )
        CommandClientRuntime.setDataVisible(true)
        CommandClientRuntime.setLearningEnabled(true)
        assertTrue(latch.get().await(1, TimeUnit.SECONDS))
        assertEquals(true to true, attachments.last())

        val initialSnapshot = CommandClientRuntime.TrafficSnapshot(1, 2, 100L, 200L)
        CommandClientRuntime.publishStatusSnapshotForTesting(initialSnapshot)
        assertEquals(initialSnapshot, CommandClientRuntime.statusFlow.value)

        // Screen turns off: observer detaches both Data and Learning streams, clears live traffic
        // observation state, and preserves the event-driven Groups summary on the action channel.
        latch.set(CountDownLatch(1))
        expectedPair.set(false to false)
        CommandClientRuntime.setScreenInteractive(false)
        assertTrue(latch.get().await(1, TimeUnit.SECONDS))
        assertEquals(false to false, attachments.last())
        assertNull(CommandClientRuntime.statusFlow.value)
        assertTrue(CommandClientRuntime.connectionsFlow.value.isEmpty())
        assertEquals("MainProxy", CommandClientRuntime.groupsSummaryFlow.value)

        // In-flight status snapshots arriving after screen-off must not wake UI flows.
        CommandClientRuntime.publishStatusSnapshotForTesting(
            CommandClientRuntime.TrafficSnapshot(3, 4, 500L, 900L),
        )
        assertNull(CommandClientRuntime.statusFlow.value)

        // Screen turns back on: active Data + Learning subscriptions reattach automatically.
        latch.set(CountDownLatch(1))
        expectedPair.set(true to true)
        CommandClientRuntime.setScreenInteractive(true)
        assertTrue(latch.get().await(1, TimeUnit.SECONDS))
        assertEquals(true to true, attachments.last())
    }

    @Test
    fun probeLoopParksDuringScreenOffAndPreservesRemainingBackoffAcrossBriefWake() = runTest {
        val loop = ExperimentProbeLoop(nowMillis = { testScheduler.currentTime })
        val rounds = AtomicInteger()
        val job = launch {
            loop.run {
                rounds.incrementAndGet()
                60_000L
            }
        }

        // Initial active round executes immediately and schedules next round at t = 60_000ms.
        runCurrent()
        assertEquals(1, rounds.get())

        // At t = 10_000ms screen turns off; 1 hour of sleep must execute zero background rounds.
        advanceTimeBy(10_000L)
        runCurrent()
        loop.setInteractive(false)
        runCurrent()

        advanceTimeBy(5_000L)
        runCurrent()
        assertEquals(1, rounds.get())

        // Brief wake at t = 15_000ms still has 45_000ms of backoff remaining: no immediate probe.
        loop.setInteractive(true)
        runCurrent()
        assertEquals(1, rounds.get())

        advanceTimeBy(44_999L)
        runCurrent()
        assertEquals(1, rounds.get())

        advanceTimeBy(1L)
        runCurrent()
        assertEquals(2, rounds.get())

        // Long sleep past deadline (t = 60_000ms -> 400_000ms while screen off): zero probes while
        // screen is off, followed by one immediate probe when screen turns on.
        loop.setInteractive(false)
        runCurrent()
        advanceTimeBy(340_000L)
        runCurrent()
        assertEquals(2, rounds.get())

        loop.setInteractive(true)
        runCurrent()
        assertEquals(3, rounds.get())

        job.cancel()
    }

    @Test
    fun probeLoopProbesImmediatelyOnWakeWhenNetworkInvalidatedDuringSleep() = runTest {
        val loop = ExperimentProbeLoop(nowMillis = { testScheduler.currentTime })
        val rounds = AtomicInteger()
        val job = launch {
            loop.run {
                rounds.incrementAndGet()
                300_000L
            }
        }

        runCurrent()
        assertEquals(1, rounds.get())

        // Screen turns off 5s into a 300s healthy backoff; network changes twice in pocket.
        advanceTimeBy(5_000L)
        loop.setInteractive(false)
        runCurrent()

        loop.wakeAndInvalidateDeadline()
        loop.wakeAndInvalidateDeadline()
        advanceTimeBy(20_000L)
        runCurrent()
        assertEquals("Network changes while screen is off must not probe in pocket", 1, rounds.get())

        // Turning screen on at t = 25s (well before 300s) probes immediately due to invalidation.
        loop.setInteractive(true)
        runCurrent()
        assertEquals(2, rounds.get())

        job.cancel()
    }

    @Test
    fun statusSurfaceGateCancelsListenersWhileScreenOffAndSkipsUnchangedWakeNotification() = runTest {
        val interactive = MutableStateFlow(true)
        val rawState = MutableStateFlow("Reachable · 18 ms")
        val activeSubscriptions = AtomicInteger()
        val emissions = mutableListOf<String>()

        val gated = SystemStatusSurface.gateWhileInteractive(interactive) {
            callbackFlow {
                activeSubscriptions.incrementAndGet()
                val forwarding = launch {
                    rawState.collect { trySend(it) }
                }
                awaitClose {
                    forwarding.cancel()
                    activeSubscriptions.decrementAndGet()
                }
            }.flatMapLatest { projection ->
                flow {
                    emit(projection)
                    if (projection.endsWith("ms")) {
                        delay(121_000L)
                        emit(projection.substringBefore(" · "))
                    }
                }
            }
        }

        val collector = launch {
            gated.collect { emissions.add(it) }
        }

        runCurrent()
        assertEquals(1, activeSubscriptions.get())
        assertEquals(listOf("Reachable · 18 ms"), emissions)

        // Screen turns off: upstream callbackFlow & 121s expiry timer tear down immediately.
        interactive.value = false
        runCurrent()
        assertEquals(0, activeSubscriptions.get())

        advanceTimeBy(200_000L)
        runCurrent()
        assertEquals(listOf("Reachable · 18 ms"), emissions)

        // Brief wake when projection is unchanged must not re-emit duplicate Binder updates.
        interactive.value = true
        runCurrent()
        assertEquals(1, activeSubscriptions.get())
        assertEquals(listOf("Reachable · 18 ms"), emissions)

        // State changes while screen is off -> zero emissions during sleep, immediate emit on wake.
        interactive.value = false
        runCurrent()
        rawState.value = "No internet · —"
        advanceTimeBy(30_000L)
        runCurrent()
        assertEquals(listOf("Reachable · 18 ms"), emissions)

        interactive.value = true
        runCurrent()
        assertEquals(listOf("Reachable · 18 ms", "No internet · —"), emissions)

        collector.cancel()
    }

    @Test
    fun mockLocationNextFixDelaySlowsStaticPausedAndCompletedFixesToFiveSeconds() {
        assertEquals(
            5_000L,
            MockLocationService.nextMockFixDelayMillis(routeState = ""),
        )
        assertEquals(
            5_000L,
            MockLocationService.nextMockFixDelayMillis(
                routeState = "Paused",
                intervalSeconds = 1,
                durationSeconds = 60,
                elapsedSeconds = 15.0,
            ),
        )
        assertEquals(
            5_000L,
            MockLocationService.nextMockFixDelayMillis(
                routeState = "Completed",
                intervalSeconds = 1,
                durationSeconds = 60,
                elapsedSeconds = 60.0,
            ),
        )
        assertEquals(
            2_000L,
            MockLocationService.nextMockFixDelayMillis(
                routeState = "Moving",
                intervalSeconds = 2,
                durationSeconds = 60,
                elapsedSeconds = 10.0,
            ),
        )
        assertEquals(
            350L,
            MockLocationService.nextMockFixDelayMillis(
                routeState = "Moving",
                intervalSeconds = 2,
                durationSeconds = 60,
                elapsedSeconds = 59.65,
            ),
        )
    }

    @Test
    fun screenInteractiveCoordinatorDeduplicatesTransitionsAndOrdersPauseWake() {
        val events = mutableListOf<String>()
        val coordinator = ScreenInteractiveCoordinator(
            onCorePause = { events.add("core:pause") },
            onCoreWake = { events.add("core:wake") },
            onExperimentInteractive = { active -> events.add("experiment:$active") },
            onSurfaceInteractive = { active -> events.add("surface:$active") },
        )

        // Duplicate screen-on when already interactive is a no-op.
        coordinator.onScreenInteractive(true)
        assertTrue(events.isEmpty())

        // Screen-off quiesces UI/experiment observers first, then pauses core; duplicate off is ignored.
        coordinator.onScreenInteractive(false)
        coordinator.onScreenInteractive(false)
        assertEquals(
            listOf("surface:false", "experiment:false", "core:pause"),
            events,
        )

        // Screen-on wakes core before resuming experiment and UI surface; duplicate on is ignored.
        events.clear()
        coordinator.onScreenInteractive(true)
        coordinator.onScreenInteractive(true)
        assertEquals(
            listOf("core:wake", "experiment:true", "surface:true"),
            events,
        )
    }
}
