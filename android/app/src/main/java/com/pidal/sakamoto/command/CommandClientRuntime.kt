package com.pidal.sakamoto.command

import com.pidal.sakamoto.runtime.ConfigRepository
import com.pidal.sakamoto.runtime.MobilecoreRuntime
import com.pidal.sakamoto.runtime.TailscaleBinding
import com.pidal.sakamoto.runtime.TailscalePingOutcome
import com.pidal.sakamoto.runtime.TailscaleRuntime
import io.nekohasekai.libbox.CommandClient
import io.nekohasekai.libbox.CommandClientHandler
import io.nekohasekai.libbox.CommandClientOptions
import io.nekohasekai.libbox.ConnectionEvents
import io.nekohasekai.libbox.Connections
import io.nekohasekai.libbox.Libbox
import io.nekohasekai.libbox.LogIterator
import io.nekohasekai.libbox.OutboundGroupIterator
import io.nekohasekai.libbox.OutboundGroupItemIterator
import io.nekohasekai.libbox.StatusMessage
import io.nekohasekai.libbox.StringIterator
import io.nekohasekai.libbox.TailscalePingHandler
import io.nekohasekai.libbox.TailscalePingResult
import io.nekohasekai.libbox.TailscaleStatusHandler
import io.nekohasekai.libbox.TailscaleStatusSubscription
import io.nekohasekai.libbox.TailscaleStatusUpdate
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * App-process side of the libbox command channel — the Android mirror of the
 * iOS app's LibboxCoreCommanding. libbox's CommandServer runs inside the
 * tunnel service (bg/TunnelBoxService); this CommandClient connects to it
 * over libbox's own local transport (same mechanism upstream SFA uses — the
 * channel is libbox-internal, there is no app-group/socket path to manage).
 *
 * The action channel carries Groups and ClashMode while the VPN runs.
 * An independent observer carries Status/Connections only for visible Data,
 * plus Connections/Log when background learning needs flow evidence.
 * Data uses one-second native updates; learning alone uses five seconds.
 * Observation changes preserve the action client and the running core.
 *
 * Clash-mode words are the routing-mode words ("Rule"/"Global"/"Direct"):
 * cycling computes the NEXT word with Mobilecore.nextRoutingMode (the Go
 * bridge owns the cycle), then applies it with client.setClashMode.
 *
 * Verified through the native power observation instrumentation lane.
 */
object CommandClientRuntime : CommandClientHandler {

    data class TrafficSnapshot(
        val connectionsIn: Int,
        val connectionsOut: Int,
        val uplink: Long,
        val downlink: Long,
    )

    data class ConnectionRow(
        val id: String,
        val name: String,
        val source: String,
        val destination: String,
        val outbound: String,
        val rule: String,
        val closed: Boolean,
    )

    internal interface ConnectionBatch {
        fun forwardToExperiment()
        fun applyTo(tracker: ConnectionTracker)
    }

    internal interface ConnectionTracker {
        fun apply(batch: ConnectionBatch)
        fun snapshotRows(limit: Int = 100): List<ConnectionRow>
    }

    internal interface PingSessionHandle : AutoCloseable {
        override fun close()
    }

    internal interface TailscalePingCallbacks {
        fun onPingResult(outcome: TailscalePingOutcome)
        fun onError(message: String?)
    }

    internal interface PingClient {
        fun startPing(endpointTag: String, peerIP: String, callbacks: TailscalePingCallbacks): PingSessionHandle
    }

    private class LibboxConnectionBatch(private val events: ConnectionEvents) : ConnectionBatch {
        override fun forwardToExperiment() {
            com.pidal.sakamoto.runtime.ExperimentRuntime.connection(events)
        }

        override fun applyTo(tracker: ConnectionTracker) {
            tracker.apply(this)
        }

        fun applyNative(list: Connections) {
            list.applyEvents(events)
        }
    }

    private class LibboxConnectionTracker : ConnectionTracker {
        private val list = Libbox.newConnections()

        override fun apply(batch: ConnectionBatch) {
            (batch as LibboxConnectionBatch).applyNative(list)
        }

        override fun snapshotRows(limit: Int): List<ConnectionRow> {
            list.sortByDate()
            val iterator = list.iterator()
            val rows = mutableListOf<ConnectionRow>()
            while (iterator.hasNext() && rows.size < limit) {
                val connection = iterator.next()
                rows.add(
                    ConnectionRow(
                        id = connection.id,
                        name = connection.domain.ifEmpty { connection.destination },
                        source = connection.source,
                        destination = connection.destination,
                        outbound = connection.outbound,
                        rule = connection.rule,
                        closed = connection.closedAt != 0L,
                    ),
                )
            }
            return rows
        }
    }

    private sealed interface IntakeEvent {
        val generation: Long

        data class Connections(
            override val generation: Long,
            val data: Boolean,
            val learning: Boolean,
            val batch: ConnectionBatch,
        ) : IntakeEvent

        data class Logs(
            override val generation: Long,
            val messages: List<String>,
        ) : IntakeEvent
    }

    @Volatile private var client: CommandClient? = null
    private val actionGeneration = java.util.concurrent.atomic.AtomicLong()

    private class ActionHandler(private val generation: Long) : CommandClientHandler by CommandClientRuntime {
        private fun lifecycle(action: () -> Unit) = synchronized(CommandClientRuntime) {
            if (actionGeneration.get() == generation && client != null) action()
        }

        override fun connected() = lifecycle { CommandClientRuntime.connected() }
        override fun disconnected(message: String?) = lifecycle { CommandClientRuntime.disconnected(message) }
        override fun writeGroups(message: OutboundGroupIterator?) { writeGroupSnapshot(message, generation) }

        override fun initializeClashMode(modeList: StringIterator?, currentMode: String?) {
            val updated = synchronized(CommandClientRuntime) {
                if (actionGeneration.get() == generation && client != null && currentMode != null) {
                    MobilecoreRuntime.setRoutingMode(currentMode)
                    true
                } else false
            }
            if (updated) com.pidal.sakamoto.runtime.ExperimentRuntime.modeChanged()
        }

        override fun updateClashMode(newMode: String?) {
            val updated = synchronized(CommandClientRuntime) {
                if (actionGeneration.get() == generation && client != null && newMode != null) {
                    MobilecoreRuntime.setRoutingMode(newMode)
                    true
                } else false
            }
            if (updated) com.pidal.sakamoto.runtime.ExperimentRuntime.modeChanged()
        }
    }

    @Volatile private var dataVisible = false
    private val learningEnabled = java.util.concurrent.atomic.AtomicBoolean()
    private val screenInteractive = java.util.concurrent.atomic.AtomicBoolean(true)
    private var observer: CommandClient? = null
    private val observerGeneration = java.util.concurrent.atomic.AtomicLong()
    private val observerConfigLock = Any()
    private val observerExecutor = java.util.concurrent.Executors.newSingleThreadExecutor()
    private val observerScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val intakeDispatcher = java.util.concurrent.Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "sakamoto-observer-intake").apply { isDaemon = true }
    }.asCoroutineDispatcher()
    private val intakeScope = CoroutineScope(SupervisorJob() + intakeDispatcher)
    private val intakeChannel = Channel<IntakeEvent>(Channel.UNLIMITED)

    @Volatile internal var trackerFactory: () -> ConnectionTracker = { LibboxConnectionTracker() }
    @Volatile internal var connectionCoalesceMillis: Long = 200L
    @Volatile internal var logObserver: (String) -> Unit = com.pidal.sakamoto.runtime.ExperimentRuntime::log
    @Volatile internal var observerConnector: (Long, Boolean, Boolean) -> Unit = ::connectNativeObserver

    private val _channelConnected = MutableStateFlow(false)
    val channelConnected: StateFlow<Boolean> = _channelConnected

    private val _statusFlow = MutableStateFlow<TrafficSnapshot?>(null)
    val statusFlow: StateFlow<TrafficSnapshot?> = _statusFlow.asStateFlow()

    private val _groupsSummaryFlow = MutableStateFlow("")
    val groupsSummaryFlow: StateFlow<String> = _groupsSummaryFlow.asStateFlow()

    private val _connectionsFlow = MutableStateFlow<List<ConnectionRow>>(emptyList())
    val connectionsFlow: StateFlow<List<ConnectionRow>> = _connectionsFlow.asStateFlow()

    /** Latest status message for the Data page (atomic ref, UI reads copy). */
    @Volatile
    var lastStatus: StatusMessage? = null
        private set

    @Volatile
    var lastGroupsSummary: String = ""
        private set

    @Volatile
    var connections: List<ConnectionRow> = emptyList()
        private set

    private val _groups = MutableStateFlow<List<ConfigRepository.Group>>(emptyList())
    val groups: StateFlow<List<ConfigRepository.Group>> = _groups

    private val directTrackerLock = Any()
    private var directConnectionTracker: ConnectionTracker? = null

    init {
        intakeScope.launch {
            var activeTracker: ConnectionTracker? = null
            var activeTrackerGen = -1L
            var dirtyGen = -1L
            var scheduledGen = -1L
            var flushJob: Job? = null

            for (event in intakeChannel) {
                if (observerGeneration.get() != event.generation || !channelConnected.value) continue
                try {
                    when (event) {
                        is IntakeEvent.Logs -> {
                            for (message in event.messages) {
                                if (observerGeneration.get() != event.generation || !channelConnected.value) break
                                logObserver(message)
                            }
                        }

                        is IntakeEvent.Connections -> {
                            if (event.learning) {
                                event.batch.forwardToExperiment()
                            }
                            if (event.data && observerGeneration.get() == event.generation && channelConnected.value && dataVisible && screenInteractive.get()) {
                                if (activeTracker == null || activeTrackerGen != event.generation) {
                                    flushJob?.cancel()
                                    flushJob = null
                                    activeTracker = trackerFactory()
                                    activeTrackerGen = event.generation
                                }
                                event.batch.applyTo(activeTracker!!)
                                dirtyGen = event.generation
                                if (flushJob?.isActive != true || scheduledGen != event.generation) {
                                    flushJob?.cancel()
                                    scheduledGen = event.generation
                                    val gen = event.generation
                                    val delayMs = connectionCoalesceMillis
                                    flushJob = launch {
                                        if (delayMs > 0L) delay(delayMs)
                                        if (dirtyGen == gen && observerGeneration.get() == gen && channelConnected.value && dataVisible && screenInteractive.get()) {
                                            val rows = activeTracker?.snapshotRows(100) ?: emptyList()
                                            publishConnectionRows(gen, rows)
                                        }
                                    }
                                }
                            }
                        }
                    }
                } catch (cancelled: kotlinx.coroutines.CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun clearObservationStateLocked() {
        lastStatus = null
        _statusFlow.value = null
        connections = emptyList()
        _connectionsFlow.value = emptyList()
    }

    private fun clearAllUiStateLocked() {
        clearObservationStateLocked()
        _groups.value = emptyList()
        lastGroupsSummary = ""
        _groupsSummaryFlow.value = ""
    }

    private fun publishStatusSnapshot(generation: Long, snapshot: TrafficSnapshot?, raw: StatusMessage?) {
        synchronized(this) {
            if (observerGeneration.get() != generation || !channelConnected.value || !dataVisible || !screenInteractive.get()) return
            lastStatus = raw
            _statusFlow.value = snapshot
        }
    }

    private fun publishConnectionRows(generation: Long, rows: List<ConnectionRow>) {
        synchronized(this) {
            if (observerGeneration.get() != generation || !channelConnected.value || !dataVisible || !screenInteractive.get()) return
            connections = rows
            _connectionsFlow.value = rows
        }
    }

    private fun updateGroupsLocked(snapshots: List<ConfigRepository.Group>) {
        _groups.value = snapshots
        val summary = snapshots.joinToString(" · ") { it.tag }
        lastGroupsSummary = summary
        _groupsSummaryFlow.value = summary
    }

    fun setDataVisible(value: Boolean) {
        val changed = synchronized(this) {
            if (dataVisible == value) false else {
                dataVisible = value
                observerGeneration.incrementAndGet()
                clearObservationStateLocked()
                true
            }
        }
        if (changed) reconfigureObserver()
    }

    fun setLearningEnabled(value: Boolean) {
        // Learning lifecycle calls can hold the experiment lock while observer callbacks need it.
        if (learningEnabled.getAndSet(value) == value) return
        reconfigureObserver()
    }

    fun setScreenInteractive(value: Boolean) {
        val changed = synchronized(this) {
            if (screenInteractive.getAndSet(value) == value) false else {
                observerGeneration.incrementAndGet()
                if (!value) clearObservationStateLocked()
                true
            }
        }
        if (changed) reconfigureObserver()
    }

    /** Serial attachment and generation checks make rapid hide/stop safe.
     * The action client is never replaced when observation demand changes. */
    private fun reconfigureObserver() {
        val generation: Long
        val data: Boolean
        val learning: Boolean
        synchronized(observerConfigLock) {
            generation = observerGeneration.incrementAndGet()
            val interactive = screenInteractive.get()
            data = dataVisible && interactive
            learning = learningEnabled.get() && interactive
        }
        val connector = observerConnector
        observerExecutor.execute {
            if (observerGeneration.get() != generation) return@execute
            connector(generation, data, learning)
        }
    }

    private fun connectNativeObserver(generation: Long, data: Boolean, learning: Boolean) {
        runCatching { observer?.disconnect() }
        observer = null
        if (!channelConnected.value || (!data && !learning)) return
        val options = CommandClientOptions()
        if (data) options.addCommand(Libbox.CommandStatus)
        options.addCommand(Libbox.CommandConnections)
        if (learning) options.addCommand(Libbox.CommandLog)
        // Native time.Duration is nanoseconds. Learning ignores byte
        // updates; new/closed evidence is still delivered immediately.
        options.statusInterval = if (data) 1_000_000_000L else 5_000_000_000L
        val candidate = Libbox.newCommandClient(ObservationHandler(generation, data, learning), options)
        observer = candidate
        try { candidate.connect() }
        catch (_: Exception) { retryObserver(generation) }
        if (observerGeneration.get() != generation || !channelConnected.value) {
            runCatching { candidate.disconnect() }
            if (observer === candidate) observer = null
        }
    }

    private fun retryObserver(generation: Long) {
        synchronized(this) {
            if (observerGeneration.get() != generation) return
            clearObservationStateLocked()
        }
        observerScope.launch {
            delay(2000)
            if (observerGeneration.get() == generation && channelConnected.value) reconfigureObserver()
        }
    }

    private class ObservationHandler(
        private val generation: Long,
        private val data: Boolean,
        private val learning: Boolean,
    ) : CommandClientHandler by CommandClientRuntime {
        private var firstLogs = true

        override fun connected() {}

        override fun disconnected(message: String?) {
            retryObserver(generation)
        }

        override fun writeStatus(message: StatusMessage?) {
            if (!data) return
            if (observerGeneration.get() != generation || !channelConnected.value) return
            val snapshot = message?.let {
                TrafficSnapshot(it.connectionsIn, it.connectionsOut, it.uplink, it.downlink)
            }
            publishStatusSnapshot(generation, snapshot, message)
        }

        override fun writeConnectionEvents(events: ConnectionEvents?) {
            if (events == null) return
            if (observerGeneration.get() != generation || !channelConnected.value) return
            intakeChannel.trySend(IntakeEvent.Connections(generation, data, learning, LibboxConnectionBatch(events)))
        }

        override fun writeLogs(messageList: LogIterator?) {
            if (observerGeneration.get() != generation || !channelConnected.value) return
            if (firstLogs) {
                firstLogs = false
                return
            }
            if (!learning || messageList == null) return
            val messages = mutableListOf<String>()
            while (messageList.hasNext()) {
                messages.add(messageList.next().message)
            }
            if (messages.isNotEmpty()) {
                intakeChannel.trySend(IntakeEvent.Logs(generation, messages))
            }
        }
    }

    fun start() {
        val candidate: CommandClient
        val generation: Long
        synchronized(this) {
            if (client != null) return
            generation = actionGeneration.incrementAndGet()
            val options = CommandClientOptions()
            options.addCommand(Libbox.CommandGroup)
            options.addCommand(Libbox.CommandClashMode)
            options.statusInterval = 1_000_000_000L
            candidate = Libbox.newCommandClient(ActionHandler(generation), options)
            client = candidate
        }
        try { candidate.connect() }
        catch (error: Exception) {
            synchronized(this) {
                if (actionGeneration.get() == generation) {
                    client = null
                    MobilecoreRuntime.setNotice("command client: ${error.message}")
                }
            }
        }
        if (actionGeneration.get() != generation || client !== candidate) runCatching { candidate.disconnect() }
    }

    fun stop() {
        val current = synchronized(this) {
            actionGeneration.incrementAndGet()
            observerGeneration.incrementAndGet()
            screenInteractive.set(true)
            _channelConnected.value = false
            clearAllUiStateLocked()
            val old = client
            client = null
            stopTailscaleSubscription()
            old
        }
        synchronized(directTrackerLock) { directConnectionTracker = null }
        reconfigureObserver()
        runCatching { current?.disconnect() }
    }

    fun setClashMode(mode: String) {
        try {
            (client ?: error("Command channel unavailable")).setClashMode(mode.lowercase())
        } catch (e: Exception) {
            MobilecoreRuntime.setNotice("mode change: ${e.message}")
        }
    }

    fun urlTest(outboundTag: String) {
        if (outboundTag.isBlank()) {
            MobilecoreRuntime.setNotice("no selected node to test yet")
            return
        }
        MobilecoreRuntime.setNodeTesting(true)
        try {
            (client ?: error("Command channel unavailable")).urlTest(outboundTag)
        } catch (e: Exception) {
            MobilecoreRuntime.setNodeTesting(false)
            MobilecoreRuntime.setNotice("url test: ${e.message}")
        }
    }

    fun selectOutbound(groupTag: String, outboundTag: String): Boolean {
        return try {
            (client ?: error("Connect the tunnel before selecting a node")).selectOutbound(groupTag, outboundTag)
            true
        } catch (e: Exception) {
            MobilecoreRuntime.setNotice("select: ${e.message}")
            false
        }
    }

    /** Ask the running core to reload with the current staged config. */
    fun reloadService(expected: ConfigRepository.StagedConfig? = null): Boolean {
        return try {
            if (expected != null) com.pidal.sakamoto.bg.TunnelBoxService.applySaved(expected)
            else (client ?: error("Connect the tunnel before applying configuration")).serviceReload()
            true
        } catch (e: Exception) {
            MobilecoreRuntime.setNotice("reload: ${e.message}")
            false
        }
    }

    // --- Built-in Tailscale endpoint (libbox v1.14.2 command RPCs) ---------
    // Same surface as the iOS app's LibboxCoreCommanding + TailscaleController:
    // SubscribeTailscaleStatus / SetTailscaleExitNode / TailscaleLogout /
    // StartTailscalePing. NOT wired on purpose: Taildrop / Tailscale SSH /
    // serve — see TailscaleCapabilities.unsupported.

    private var tailscaleSubscription: TailscaleStatusSubscription? = null
    private val pingGeneration = java.util.concurrent.atomic.AtomicLong()
    private val pingLock = Any()
    private var pingJob: Job? = null
    private val pingScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    fun cancelTailscalePing() {
        val previous = synchronized(pingLock) {
            pingGeneration.incrementAndGet()
            pingJob.also { pingJob = null }
        }
        previous?.cancel()
    }

    /** Subscribe to the tailnet status stream (one live subscription). */
    fun subscribeTailscaleStatus() {
        val current = client ?: run {
            TailscaleRuntime.setNotice("command channel not connected")
            return
        }
        if (tailscaleSubscription != null) return
        try {
            tailscaleSubscription = current.subscribeTailscaleStatus(tailscaleStatusHandler)
            TailscaleRuntime.setSubscribed(true)
        } catch (e: Exception) {
            tailscaleSubscription = null
            TailscaleRuntime.setSubscribed(false)
            TailscaleRuntime.setNotice("tailscale subscribe: ${e.message}")
        }
    }

    fun stopTailscaleSubscription() {
        cancelTailscalePing()
        tailscaleSubscription?.let { runCatching { it.close() } }
        tailscaleSubscription = null
        TailscaleRuntime.setSubscribed(false)
    }

    /** Pick a peer as exit node. Empty stableID clears the selection. */
    fun setTailscaleExitNode(endpointTag: String, stableID: String) {
        try {
            (client ?: error("Command channel unavailable")).setTailscaleExitNode(endpointTag, stableID)
        } catch (e: Exception) {
            TailscaleRuntime.setNotice("exit node: ${e.message}")
        }
    }

    fun tailscaleLogout(endpointTag: String) {
        try {
            (client ?: error("Command channel unavailable")).tailscaleLogout(endpointTag)
        } catch (e: Exception) {
            TailscaleRuntime.setNotice("logout: ${e.message}")
        }
    }

    /** Latency probe of one peer (direct vs DERP relay). */
    fun startTailscalePing(endpointTag: String, peerIP: String) {
        val current = client ?: run {
            TailscaleRuntime.setNotice("command channel not connected")
            return
        }
        val pingClient = object : PingClient {
            override fun startPing(
                endpointTag: String,
                peerIP: String,
                callbacks: TailscalePingCallbacks,
            ): PingSessionHandle {
                val handler = object : TailscalePingHandler {
                    override fun onPingResult(result: TailscalePingResult?) {
                        if (result != null) callbacks.onPingResult(TailscaleBinding.mapPing(result))
                    }

                    override fun onError(message: String?) {
                        callbacks.onError(message)
                    }
                }
                val session = current.startTailscalePing(endpointTag, peerIP, handler)
                return object : PingSessionHandle {
                    override fun close() {
                        session.close()
                    }
                }
            }
        }
        startTailscalePingWithClient(pingClient, endpointTag, peerIP)
    }

    internal fun startTailscalePingWithClient(
        pingClient: PingClient,
        endpointTag: String,
        peerIP: String,
        timeoutMillis: Long = 5000L,
    ): Job {
        val job = synchronized(pingLock) {
            val previous = pingJob
            val nextGeneration = pingGeneration.incrementAndGet()
            val launched = pingScope.launch(start = CoroutineStart.LAZY) {
                val done = CompletableDeferred<Unit>()
                val callbacks = object : TailscalePingCallbacks {
                    private fun record(outcome: TailscalePingOutcome) {
                        if (pingGeneration.get() == nextGeneration && channelConnected.value) {
                            TailscaleRuntime.appendPing(outcome, "$endpointTag / $peerIP")
                        }
                    }

                    override fun onPingResult(outcome: TailscalePingOutcome) {
                        record(outcome)
                        done.complete(Unit)
                    }

                    override fun onError(message: String?) {
                        record(TailscalePingOutcome(0.0, false, "", "", "", message ?: "ping error"))
                        done.complete(Unit)
                    }
                }
                try {
                    if (pingGeneration.get() != nextGeneration || !channelConnected.value) return@launch
                    val session = pingClient.startPing(endpointTag, peerIP, callbacks)
                    try {
                        withTimeoutOrNull(timeoutMillis) { done.await() }
                    } finally {
                        runCatching { session.close() }
                    }
                } catch (error: kotlinx.coroutines.CancellationException) {
                    throw error
                } catch (error: Exception) {
                    callbacks.onError(error.message ?: "start failed")
                }
            }
            pingJob = launched
            previous?.cancel()
            launched
        }
        job.start()
        return job
    }

    private val tailscaleStatusHandler = object : TailscaleStatusHandler {
        override fun onStatusUpdate(status: TailscaleStatusUpdate?) {
            if (status == null) return
            TailscaleRuntime.applyEndpoints(TailscaleBinding.mapUpdate(status.endpoints()))
        }

        override fun onError(message: String?) {
            TailscaleRuntime.setNotice(message ?: "tailscale status error")
        }
    }

    // --- CommandClientHandler (libbox v1.14.2 surface) ----------------------

    override fun connected() {
        _channelConnected.value = true
        reconfigureObserver()
    }

    override fun disconnected(message: String?) {
        synchronized(this) {
            observerGeneration.incrementAndGet()
            _channelConnected.value = false
            // Service gone: the tunnel service owns the service-state vocabulary;
            // nothing to fold here beyond clearing group-derived UI state.
            clearAllUiStateLocked()
            stopTailscaleSubscription()
        }
        synchronized(directTrackerLock) { directConnectionTracker = null }
        reconfigureObserver()
    }

    override fun setDefaultLogLevel(level: Int) {
    }

    override fun clearLogs() {
    }

    override fun writeLogs(messageList: LogIterator?) {
        if (messageList == null) return
        while (messageList.hasNext()) logObserver(messageList.next().message)
    }

    override fun writeStatus(message: StatusMessage?) {
        val snapshot = message?.let {
            TrafficSnapshot(it.connectionsIn, it.connectionsOut, it.uplink, it.downlink)
        }
        synchronized(this) {
            lastStatus = message
            _statusFlow.value = snapshot
        }
    }

    override fun writeGroups(message: OutboundGroupIterator?) = writeGroupSnapshot(message, actionGeneration.get())

    private fun writeGroupSnapshot(message: OutboundGroupIterator?, generation: Long) {
        if (message == null) return
        val snapshots = mutableListOf<ConfigRepository.Group>()
        while (message.hasNext()) {
            val group = message.next()
            val items = mutableListOf<ConfigRepository.GroupItem>()
            val iterator = group.items
            while (iterator.hasNext()) {
                val item = iterator.next()
                items.add(ConfigRepository.GroupItem(item.tag, item.type, item.urlTestDelay, item.urlTestTime))
            }
            snapshots.add(ConfigRepository.Group(group.tag, group.type, group.selectable, group.selected, items))
        }
        synchronized(this) {
            if (actionGeneration.get() != generation || client == null) return
            updateGroupsLocked(snapshots)
            // The primary group is stable; later selectors must not overwrite
            // the Home selected value merely because they arrived last.
            val primary = snapshots.firstOrNull { it.selectable }
            val selected = primary?.items?.firstOrNull { it.tag == primary.selected }
            if (selected != null) {
                MobilecoreRuntime.setSelectedNode(selected.tag, selected.delay)
                MobilecoreRuntime.setNodeTesting(false)
            }
        }
        if (actionGeneration.get() == generation) com.pidal.sakamoto.runtime.ExperimentRuntime.groupsChanged(snapshots)
    }

    override fun writeOutbounds(message: OutboundGroupItemIterator?) {
        // Standalone outbound listing is a Data-page follow-up.
    }

    override fun initializeClashMode(modeList: StringIterator?, currentMode: String?) {
        // Adopt the running core's mode verbatim; the cycle still goes
        // through Mobilecore.nextRoutingMode.
        if (currentMode != null) {
            MobilecoreRuntime.setRoutingMode(currentMode)
            com.pidal.sakamoto.runtime.ExperimentRuntime.modeChanged()
        }
    }

    override fun updateClashMode(newMode: String?) {
        if (newMode != null) {
            MobilecoreRuntime.setRoutingMode(newMode)
            com.pidal.sakamoto.runtime.ExperimentRuntime.modeChanged()
        }
    }

    override fun writeConnectionEvents(events: ConnectionEvents?) {
        if (events == null) return
        val rows = synchronized(directTrackerLock) {
            val tracker = directConnectionTracker ?: trackerFactory().also { directConnectionTracker = it }
            tracker.apply(LibboxConnectionBatch(events))
            tracker.snapshotRows(100)
        }
        synchronized(this) {
            connections = rows
            _connectionsFlow.value = rows
        }
    }

    fun closeConnection(id: String): Boolean {
        return try {
            val current = client ?: error("Connect the tunnel first")
            current.closeConnection(id)
            true
        } catch (error: Exception) {
            MobilecoreRuntime.setNotice("close connection: ${error.message}")
            false
        }
    }

    // --- Testing helpers (JVM unit tests without JNI libbox) --------------

    internal fun resetForTesting() {
        cancelTailscalePing()
        synchronized(this) {
            actionGeneration.incrementAndGet()
            observerGeneration.incrementAndGet()
            client = null
            dataVisible = false
            learningEnabled.set(false)
            screenInteractive.set(true)
            _channelConnected.value = false
            clearAllUiStateLocked()
        }
        synchronized(directTrackerLock) { directConnectionTracker = null }
        trackerFactory = { LibboxConnectionTracker() }
        connectionCoalesceMillis = 200L
        logObserver = com.pidal.sakamoto.runtime.ExperimentRuntime::log
        observerConnector = ::connectNativeObserver
    }

    internal fun setConnectedForTesting(connected: Boolean) {
        synchronized(this) {
            observerGeneration.incrementAndGet()
            _channelConnected.value = connected
            if (!connected) clearAllUiStateLocked()
        }
    }

    internal fun publishStatusSnapshotForTesting(snapshot: TrafficSnapshot?) {
        publishStatusSnapshot(observerGeneration.get(), snapshot, null)
    }

    internal fun publishGroupsForTesting(groups: List<ConfigRepository.Group>) {
        synchronized(this) { updateGroupsLocked(groups) }
    }

    internal fun enqueueConnectionBatchForTesting(data: Boolean, learning: Boolean, batch: ConnectionBatch) {
        val gen = observerGeneration.get()
        if (!channelConnected.value) return
        intakeChannel.trySend(IntakeEvent.Connections(gen, data, learning, batch))
    }

    internal fun enqueueLogsForTesting(messages: List<String>) {
        val gen = observerGeneration.get()
        if (!channelConnected.value) return
        intakeChannel.trySend(IntakeEvent.Logs(gen, messages))
    }
}
