package org.localsend.localsend_app.nearby

import android.app.Activity
import android.app.Application
import android.bluetooth.BluetoothAdapter
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.location.LocationManager
import android.net.wifi.WifiManager
import android.net.wifi.aware.WifiAwareManager
import android.net.wifi.p2p.WifiP2pManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean
import java.util.Locale
import java.util.Random

/**
 * Dart-facing nearby adapter. Registers:
 *  - MethodChannel "org.localsend.localsend_app/nearby"
 *  - EventChannel  "org.localsend.localsend_app/nearby_events"
 *
 * The method/event protocol is frozen in docs/nearby/engineering-contract.md
 * section 4. File bytes never pass through these channels; native only handles
 * discovery, control byte streams, and network path setup/teardown.
 */
class NearbyPlugin(
    private val activity: Activity,
    private val flutterEngine: FlutterEngine,
) : MethodChannel.MethodCallHandler {
    companion object {
        const val METHOD_CHANNEL = "org.localsend.localsend_app/nearby"
        const val EVENT_CHANNEL = "org.localsend.localsend_app/nearby_events"
        private const val CAPABILITIES_DEBOUNCE_MS = 300L
        private const val HOTSPOT_QUIESCE_DELAY_MS = 700L
        // Covers the quiesce delay plus the hotspot module's 15 s LocalOnlyHotspot watchdog.
        private const val HOTSPOT_START_WATCHDOG_MS = 16_000L
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val appContext: Context = activity.applicationContext
    private val capabilities = NearbyCapabilities(appContext)
    private val events = NearbyEventDispatcher(mainHandler)
    private val permissions = NearbyPermissions(activity, appContext)
    private val ids = NearbyIds()
    private val ble = NearbyBle(appContext, mainHandler, events, capabilities, ids)
    private val aware = NearbyAware(appContext, mainHandler, events, capabilities, ids)
    private val direct = NearbyDirect(appContext, mainHandler, events, capabilities, ids)
    private val hotspot = NearbyHotspot(appContext, mainHandler, events, capabilities)
    private val methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
    private val eventChannel = EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL)
    private val disposed = AtomicBoolean(false)

    private var advertiseToken: Long = 0L
    private var advertiseTimeout: Runnable? = null
    private var scanToken: Long = 0L
    private var scanTimeout: Runnable? = null
    private var lastAdvertisedRoles: Int? = null
    private var currentScanGeneration: Int = 0
    private var scanDeadlineElapsed: Long = 0L
    private var schedulerToken: Long = 0L
    private var schedulerRunnable: Runnable? = null
    private var schedulerActive: String? = null
    private var schedulerAware: Boolean = false
    private var schedulerDirect: Boolean = false
    private var schedulerWindowMs: Long = 6000L
    private var schedulerRetryDelayMs: Long = 0L
    private val random = Random()
    private var capabilitiesChangePending = false
    private var receiverRegistered = false
    private var lifecycleCallbacks: Application.ActivityLifecycleCallbacks? = null
    private val advertiseActiveSources = LinkedHashSet<String>()
    private val scanActiveSources = LinkedHashSet<String>()
    private val pendingResults = LinkedHashSet<PendingResult>()

    /**
     * Pending hotspot start: the single wireless slot is reserved here from the
     * moment the quiesce + delay is scheduled until the host reservation is
     * established or the pending operation is cancelled/fails. `generation`
     * increments on every schedule and every cancellation; late runnables and
     * late hotspot callbacks must match both the object identity and generation.
     */
    private inner class PendingHotspotStart(
        val pathHandle: String,
        val operationId: String,
        val generation: Long,
        val tracked: PendingResult,
    ) {
        var runnable: Runnable? = null
        var watchdog: Runnable? = null
        var launched: Boolean = false
        var cancelled: Boolean = false
    }

    private var pendingHotspotStart: PendingHotspotStart? = null
    private var hotspotStartGeneration: Long = 0L

    /**
     * Wraps a MethodChannel.Result that may complete asynchronously (permission
     * request, hotspot start, direct control connect). Completed at most once;
     * dispose() fails every still-pending waiter with DISPOSED so Dart never
     * hangs on a Result whose native callback was discarded.
     */
    private inner class PendingResult(private val delegate: MethodChannel.Result) : MethodChannel.Result {
        private val done = AtomicBoolean(false)

        fun completeSuccess(value: Any?) {
            if (done.compareAndSet(false, true)) {
                pendingResults.remove(this)
                safeSuccess(delegate, value)
            }
        }

        fun completeError(code: String, message: String?) {
            if (done.compareAndSet(false, true)) {
                pendingResults.remove(this)
                safeError(delegate, code, message)
            }
        }

        override fun success(result: Any?) = completeSuccess(result)

        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) =
            completeError(errorCode, errorMessage)

        override fun notImplemented() {
            if (done.compareAndSet(false, true)) {
                pendingResults.remove(this)
                try {
                    delegate.notImplemented()
                } catch (_: Throwable) {
                }
            }
        }
    }

    private fun trackResult(result: MethodChannel.Result): PendingResult =
        PendingResult(result).also { pendingResults.add(it) }

    init {
        events.capabilitiesProvider = { capabilities.snapshot() }
    }

    fun register() {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(events)
        registerStateReceiver()
        registerActivityCallbacks()
    }

    // ---------------------------------------------------------------------
    // MethodChannel dispatch
    // ---------------------------------------------------------------------

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (disposed.get()) {
            result.error("DISPOSED", "Nearby plugin is disposed", null)
            return
        }
        try {
            when (call.method) {
                "getCapabilities" -> result.success(capabilities.snapshot())
                "requestPermissions" -> handleRequestPermissions(call, result)
                "startAdvertising" -> handleStartAdvertising(call, result)
                "stopAdvertising" -> handleStopAdvertising(result)
                "startScan" -> handleStartScan(call, result)
                "stopScan" -> handleStopScan(result)
                "connectControl" -> handleConnectControl(call, result)
                "writeControl" -> handleWriteControl(call, result)
                "closeControl" -> handleCloseControl(call, result)
                "openAwarePath" -> handleOpenAwarePath(call, result)
                "openDirectGroup" -> handleOpenDirectGroup(call, result)
                "closePath" -> handleClosePath(call, result)
                "leaveDirectGroup" -> handleLeaveDirectGroup(call, result)
                "startHotspot" -> handleStartHotspot(call, result)
                "stopHotspot" -> handleStopHotspot(call, result)
                "joinHotspot" -> handleJoinHotspot(call, result)
                "leaveHotspot" -> handleLeaveHotspot(call, result)
                "openManagedStream", "writeManagedStream", "closeManagedStream" -> {
                    // Android does not expose a managed ordered stream for this feature.
                    result.error("unsupported", "managedStream is not supported on Android", null)
                }
                else -> result.notImplemented()
            }
        } catch (t: Throwable) {
            safeError(result, "INTERNAL_ERROR", t.message ?: "Nearby plugin failure")
        }
    }

    private fun handleRequestPermissions(call: MethodCall, result: MethodChannel.Result) {
        val raw = call.argument<List<*>>("capabilities") ?: emptyList<Any?>()
        val requested = raw.filterIsInstance<String>()
            .filter { it in NearbyCapabilities.REQUESTABLE_KEYS || it in NearbyProtocol.CAPABILITY_KEYS }
        val tracked = trackResult(result)
        permissions.request(requested) {
            if (disposed.get()) {
                tracked.completeError("DISPOSED", "Nearby plugin is disposed")
            } else {
                events.emitCapabilitiesChanged()
                tracked.completeSuccess(capabilities.snapshot())
            }
        }
    }

    private fun handleStartAdvertising(call: MethodCall, result: MethodChannel.Result) {
        val descriptor = byteArrayArgument(call.argument<Any>("descriptor"))
        if (descriptor == null || descriptor.size != NearbyProtocol.DESCRIPTOR_LEN) {
            result.error("INVALID_ARGUMENT", "descriptor must be 20 bytes", null)
            return
        }
        val parsed = NearbyProtocol.parseDescriptor(descriptor)
        if (parsed == null) {
            result.error("INVALID_ARGUMENT", "descriptor is malformed", null)
            return
        }
        val rid = call.argument<String>("rid")
        if (rid.isNullOrBlank()) {
            result.error("INVALID_ARGUMENT", "rid is required", null)
            return
        }
        val ridBytes = NearbyProtocol.decodeBase64UrlNoPadding(rid)
        if (ridBytes == null || ridBytes.size != 16 || !ridBytes.contentEquals(parsed.rid)) {
            result.error("INVALID_ARGUMENT", "rid must be the 22 character base64url form of descriptor rid", null)
            return
        }
        val roles = call.argument<Number>("roles")?.toInt()
        val declaredCaps = call.argument<Number>("capabilities")?.toInt()
        if ((roles != null && roles != parsed.roles) || (declaredCaps != null && declaredCaps != parsed.capabilities)) {
            result.error("INVALID_ARGUMENT", "roles/capabilities disagree with descriptor", null)
            return
        }
        val durationMs = call.argument<Number>("durationMs")?.toLong() ?: 120_000L
        lastAdvertisedRoles = parsed.roles

        stopAdvertisingInternal()
        val token = advertiseToken
        advertiseActiveSources.clear()
        val caps = parsed.capabilities
        var started = false
        var requested = 0
        if ((caps and NearbyProtocol.CAP_GATT_CONTROL) != 0) {
            requested += 1
            val accepted = ble.startAdvertising(descriptor) { reason ->
                onAdvertiseSourceFailed(token, "ble", reason)
            }
            if (accepted) {
                started = true
                advertiseActiveSources.add("ble")
            }
        }
        if ((caps and (NearbyProtocol.CAP_AWARE_CONTROL or NearbyProtocol.CAP_AWARE_DATA)) != 0) {
            requested += 1
            val accepted = aware.startPublishing(descriptor) { reason ->
                onAdvertiseSourceFailed(token, "aware", reason)
            }
            if (accepted) {
                started = true
                advertiseActiveSources.add("aware")
            }
        }
        if ((caps and NearbyProtocol.CAP_DIRECT) != 0) {
            requested += 1
            val accepted = direct.startAdvertising(descriptor) { reason ->
                onAdvertiseSourceFailed(token, "direct", reason)
            }
            if (accepted) {
                started = true
                advertiseActiveSources.add("direct")
            }
        }
        if (!started) {
            // No source actually started (missing permission/radio off/config failure/empty
            // descriptor capabilities): never claim advertising is running.
            if (requested == 0) {
                events.emitError("advertise", NearbyProtocol.REASON_UNAVAILABLE, "No advertising source requested")
            }
            result.success(false)
            return
        }
        if (durationMs > 0L) {
            val timeout = Runnable {
                if (advertiseToken == token && !disposed.get()) {
                    stopAdvertisingInternal()
                }
            }
            advertiseTimeout = timeout
            mainHandler.postDelayed(timeout, durationMs)
        }
        result.success(true)
    }

    private fun handleStopAdvertising(result: MethodChannel.Result) {
        stopAdvertisingInternal()
        result.success(true)
    }

    private fun stopAdvertisingInternal() {
        advertiseToken += 1
        advertiseActiveSources.clear()
        stopAdvertisingSources()
    }

    private fun onAdvertiseSourceFailed(token: Long, source: String, reason: String) {
        if (disposed.get() || token != advertiseToken) return
        if (!advertiseActiveSources.remove(source)) return
        if (advertiseActiveSources.isNotEmpty()) return
        // The accepted start lost its last active source: tell Dart so the
        // coordinator clears its advertising state instead of believing the
        // device is still discoverable.
        advertiseToken += 1
        advertiseTimeout?.let { mainHandler.removeCallbacks(it) }
        advertiseTimeout = null
        events.emitAdvertisingFailed(reason, source)
    }

    private fun stopAdvertisingSources() {
        advertiseTimeout?.let { mainHandler.removeCallbacks(it) }
        advertiseTimeout = null
        ble.stopAdvertising()
        aware.stopPublishing(emitLost = false)
        direct.stopAdvertising()
    }

    private fun handleStartScan(call: MethodCall, result: MethodChannel.Result) {
        val durationMs = call.argument<Number>("durationMs")?.toLong() ?: 15_000L
        val wantBle = call.argument<Boolean>("ble") ?: false
        val wantAware = call.argument<Boolean>("aware") ?: false
        val wantDirect = call.argument<Boolean>("direct") ?: false
        val generation = call.argument<Number>("generation")?.toInt() ?: 0
        val roleArg = call.argument<String>("role")
        scanToken += 1
        val token = scanToken
        stopScanSources(emitLost = true)
        scanActiveSources.clear()
        currentScanGeneration = generation
        scanDeadlineElapsed = if (durationMs > 0L) {
            SystemClock.elapsedRealtime() + durationMs
        } else {
            Long.MAX_VALUE / 4
        }
        var started = false
        if (wantBle) {
            val bleCap = capabilities.check(NearbyProtocol.KEY_BLE_SCAN)
            if (!bleCap.available) {
                events.emitError("ble", bleCap.reason ?: NearbyProtocol.REASON_UNSUPPORTED, "BLE scan unavailable")
            } else {
                val accepted = ble.startScan(generation) { reason ->
                    onScanSourceFailed(token, "ble", reason)
                }
                if (accepted) {
                    started = true
                    scanActiveSources.add("ble")
                }
            }
        }
        val awareCap = if (wantAware) capabilities.check(NearbyProtocol.KEY_AWARE_CONTROL) else null
        val directCap = if (wantDirect) capabilities.check(NearbyProtocol.KEY_DIRECT) else null
        if (wantAware && awareCap != null && !awareCap.available) {
            events.emitError("aware", awareCap.reason ?: NearbyProtocol.REASON_UNSUPPORTED, "Wi-Fi Aware scan unavailable")
        }
        if (wantDirect && directCap != null && !directCap.available) {
            events.emitError("direct", directCap.reason ?: NearbyProtocol.REASON_UNSUPPORTED, "Wi-Fi Direct scan unavailable")
        }
        val wantsAware = wantAware && awareCap?.available == true
        val wantsDirect = wantDirect && directCap?.available == true
        if (wantsAware && wantsDirect) {
            // F17/D6: Aware and Direct are mutually exclusive radios. Start one short window
            // (sender 3s / receiver 6s + 0-500ms jitter) and rotate within the scan deadline.
            val windowMs = scanRoleWindowBaseMs(roleArg) + random.nextInt(501)
            schedulerWindowMs = windowMs
            schedulerAware = true
            schedulerDirect = true
            schedulerRetryDelayMs = 0L
            val schedToken = ++schedulerToken
            val awareAccepted = aware.startSubscribing(generation) { reason ->
                onScanSourceFailed(token, "aware", reason)
            }
            if (awareAccepted) {
                schedulerActive = "aware"
                started = true
                scanActiveSources.add("aware")
            } else if (direct.startDiscovery(generation) { reason ->
                    onScanSourceFailed(token, "direct", reason)
                }) {
                schedulerActive = "direct"
                started = true
                scanActiveSources.add("direct")
            }
            if (started) scheduleNextRotation(schedToken)
        } else {
            if (wantsAware) {
                val accepted = aware.startSubscribing(generation) { reason ->
                    onScanSourceFailed(token, "aware", reason)
                }
                if (accepted) {
                    started = true
                    scanActiveSources.add("aware")
                }
            }
            if (wantsDirect) {
                val accepted = direct.startDiscovery(generation) { reason ->
                    onScanSourceFailed(token, "direct", reason)
                }
                if (accepted) {
                    started = true
                    scanActiveSources.add("direct")
                }
            }
        }
        if (!started) {
            stopScanSources(emitLost = true)
            events.emitError("scan", NearbyProtocol.REASON_UNAVAILABLE, "No nearby scan source started")
            result.success(false)
            return
        }
        if (durationMs > 0L) {
            val timeout = Runnable {
                if (scanToken == token && !disposed.get()) {
                    stopScanSources(emitLost = true)
                }
            }
            scanTimeout = timeout
            mainHandler.postDelayed(timeout, durationMs)
        }
        result.success(true)
    }

    private fun handleStopScan(result: MethodChannel.Result) {
        scanToken += 1
        scanActiveSources.clear()
        stopScanSources(emitLost = true)
        result.success(true)
    }

    private fun onScanSourceFailed(token: Long, source: String, reason: String) {
        if (disposed.get() || token != scanToken) return
        if (!scanActiveSources.remove(source)) return
        if (scanActiveSources.isNotEmpty()) return
        // The accepted scan lost its last running source. Echo the Dart scan
        // generation so Dart can apply ScanStartFailedEvent(generation, failure).
        val generation = currentScanGeneration
        scanToken += 1
        stopScanSources(emitLost = true)
        events.emitScanFailed(generation, reason, source)
    }

    private fun stopScanSources(emitLost: Boolean) {
        scanTimeout?.let { mainHandler.removeCallbacks(it) }
        scanTimeout = null
        cancelScheduler()
        ble.stopScan()
        aware.stopSubscribing(emitLost)
        direct.stopDiscovery(emitLost)
        scanActiveSources.clear()
        currentScanGeneration = 0
    }

    private fun cancelScheduler() {
        schedulerToken += 1
        schedulerRunnable?.let { mainHandler.removeCallbacks(it) }
        schedulerRunnable = null
        schedulerActive = null
        schedulerAware = false
        schedulerDirect = false
        schedulerRetryDelayMs = 0L
    }

    private fun scheduleScheduler(delayMs: Long, token: Long, action: () -> Unit) {
        schedulerRunnable?.let { mainHandler.removeCallbacks(it) }
        val runnable = Runnable {
            if (token != schedulerToken || disposed.get()) return@Runnable
            schedulerRunnable = null
            action()
        }
        schedulerRunnable = runnable
        mainHandler.postDelayed(runnable, delayMs.coerceAtLeast(1L))
    }

    private fun scanRoleWindowBaseMs(roleArg: String?): Long {
        when (roleArg?.lowercase(Locale.US)) {
            "send", "sender", "initiator", "client" -> return 3_000L
            "receive", "receiver", "responder", "server" -> return 6_000L
        }
        val roles = lastAdvertisedRoles
        if (roles != null) {
            val hasSend = (roles and NearbyProtocol.ROLE_SEND) != 0
            val hasReceive = (roles and NearbyProtocol.ROLE_RECEIVE) != 0
            if (hasSend && !hasReceive) return 3_000L
            if (hasReceive && !hasSend) return 6_000L
        }
        return 6_000L
    }

    private fun scheduleNextRotation(token: Long) {
        if (token != schedulerToken) return
        val delay = schedulerWindowMs.coerceAtLeast(500L)
        scheduleScheduler(delay, token) { rotateScanSource(token) }
    }

    private fun rotateScanSource(token: Long) {
        if (token != schedulerToken || disposed.get()) return
        val now = SystemClock.elapsedRealtime()
        if (now >= scanDeadlineElapsed) return
        val active = schedulerActive
        if (active != null) {
            scanActiveSources.remove(active)
            when (active) {
                "aware" -> aware.stopSubscribing(emitLost = true)
                "direct" -> direct.stopDiscovery(emitLost = true)
            }
        }
        schedulerActive = null
        // Alternate: after Aware try Direct first and vice versa.
        val preferDirect = active != "direct"
        if (startScheduledSource(preferDirect, token)) {
            schedulerRetryDelayMs = 0L
            scheduleNextRotation(token)
            return
        }
        // System busy / rate limited: back off and retry within the remaining scan window.
        schedulerRetryDelayMs = when {
            schedulerRetryDelayMs <= 0L -> 250L
            schedulerRetryDelayMs >= 2_000L -> 2_000L
            else -> minOf(2_000L, schedulerRetryDelayMs * 2)
        }
        val retryDelay = schedulerRetryDelayMs
        if (now + retryDelay < scanDeadlineElapsed) {
            scheduleScheduler(retryDelay, token) { rotateScanSource(token) }
        }
    }

    private fun startScheduledSource(preferDirect: Boolean, token: Long): Boolean {
        if (token != schedulerToken) return false
        val scanTokenNow = scanToken
        val order = if (preferDirect) {
            listOf("direct", "aware")
        } else {
            listOf("aware", "direct")
        }
        for (source in order) {
            if (source == "direct" && schedulerDirect) {
                if (direct.startDiscovery(currentScanGeneration) { reason ->
                        onScanSourceFailed(scanTokenNow, "direct", reason)
                    }) {
                    schedulerActive = "direct"
                    scanActiveSources.add("direct")
                    return true
                }
            } else if (source == "aware" && schedulerAware) {
                if (aware.startSubscribing(currentScanGeneration) { reason ->
                        onScanSourceFailed(scanTokenNow, "aware", reason)
                    }) {
                    schedulerActive = "aware"
                    scanActiveSources.add("aware")
                    return true
                }
            }
        }
        return false
    }

    private fun handleConnectControl(call: MethodCall, result: MethodChannel.Result) {
        val transport = call.argument<String>("transport")
        if (transport == null) {
            result.error("INVALID_ARGUMENT", "transport is required", null)
            return
        }
        val sourceHandle = call.argument<String>("sourceHandle")
        when (transport) {
            NearbyProtocol.TRANSPORT_BLE_GATT -> {
                completeConnectResult(result, ble.connectGattClient(sourceHandle), "ble")
            }
            NearbyProtocol.TRANSPORT_AWARE_MESSAGE -> {
                completeConnectResult(result, aware.connectControl(sourceHandle), "aware")
            }
            NearbyProtocol.TRANSPORT_DIRECT_TCP -> {
                val host = call.argument<String>("host")
                val port = call.argument<Number>("port")?.toInt()
                if (!direct.hasActivePath() && (
                        hotspot.hasActivePath() || aware.hasActivePath() ||
                            pendingHotspotStart != null || direct.isReleasing()
                        )
                ) {
                    completeConnectResult(
                        result,
                        TransportConnectResult(reason = NearbyProtocol.REASON_BUSY, detail = "Another temporary network path is active"),
                        "direct",
                    )
                    return
                }
                val tracked = trackResult(result)
                direct.connectControlDirect(sourceHandle, host, port) { outcome ->
                    if (disposed.get()) {
                        tracked.completeError("DISPOSED", "Nearby plugin is disposed")
                    } else {
                        completeConnectResult(tracked, outcome, "direct")
                    }
                }
            }
            NearbyProtocol.TRANSPORT_MANAGED_STREAM -> {
                result.error("unsupported", "managedStream is not supported on Android", null)
            }
            else -> result.error("unsupported", "Unknown transport", null)
        }
    }

    private fun completeConnectResult(result: MethodChannel.Result, outcome: TransportConnectResult, scope: String) {
        val transportId = outcome.transportId
        if (transportId != null) {
            result.success(mapOf("transportId" to transportId))
        } else {
            val reason = outcome.reason ?: NearbyProtocol.REASON_LINK_FAILED
            val detail = outcome.detail ?: "Unable to open control transport"
            events.emitError(scope, reason, detail)
            result.error(reason, detail, null)
        }
    }

    private fun handleWriteControl(call: MethodCall, result: MethodChannel.Result) {
        val transportId = call.argument<String>("transportId")
        val data = byteArrayArgument(call.argument<Any>("data"))
        if (transportId == null || data == null) {
            result.error("INVALID_ARGUMENT", "transportId and data are required", null)
            return
        }
        val accepted: Boolean = when {
            ble.hasTransport(transportId) -> ble.writeControl(transportId, data) ?: false
            aware.hasTransport(transportId) -> aware.writeControl(transportId, data) ?: false
            direct.hasTransport(transportId) -> direct.writeControl(transportId, data) ?: false
            else -> false
        }
        result.success(accepted)
    }

    private fun handleCloseControl(call: MethodCall, result: MethodChannel.Result) {
        val transportId = call.argument<String>("transportId")
        if (transportId == null) {
            result.error("INVALID_ARGUMENT", "transportId is required", null)
            return
        }
        if (ble.hasTransport(transportId)) ble.closeControl(transportId)
        if (aware.hasTransport(transportId)) aware.closeControl(transportId)
        if (direct.hasTransport(transportId)) direct.closeControl(transportId)
        result.success(true)
    }

    private fun handleOpenAwarePath(call: MethodCall, result: MethodChannel.Result) {
        val pathHandle = call.argument<String>("pathHandle")
        val passphrase = call.argument<String>("passphrase") ?: ""
        val localPort = call.argument<Number>("localPort")?.toInt()
        if (pathHandle.isNullOrBlank() || localPort == null) {
            result.error("INVALID_ARGUMENT", "pathHandle and localPort are required", null)
            return
        }
        // One temporary Wi-Fi network path at a time: reject while a hotspot or
        // Direct group is active (busy), symmetric with the hotspot guard below.
        if (hotspot.hasActivePath() || direct.hasActivePath() || direct.isReleasing() || pendingHotspotStart != null) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_AWARE, NearbyProtocol.REASON_BUSY)
            result.success(false)
            return
        }
        val awareHandle = call.argument<String>("awareHandle")
        val rid = call.argument<String>("rid")
        val initiator = call.argument<Boolean>("initiator")
        val peerRef = call.argument<String>("peerRef")
        result.success(aware.openPath(pathHandle, awareHandle, passphrase, localPort, rid, initiator, peerRef))
    }

    private fun handleOpenDirectGroup(call: MethodCall, result: MethodChannel.Result) {
        val pathHandle = call.argument<String>("pathHandle")
        val serviceHandle = call.argument<String>("serviceHandle")
        if (pathHandle.isNullOrBlank()) {
            result.error("INVALID_ARGUMENT", "pathHandle is required", null)
            return
        }
        if (hotspot.hasActivePath() || aware.hasActivePath() || direct.isReleasing() || pendingHotspotStart != null) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_DIRECT, NearbyProtocol.REASON_BUSY)
            result.success(false)
            return
        }
        val group = call.argument<String>("groupName")
        if (group != null) {
            val key = call.argument<String>("passphrase")
            if (android.os.Build.VERSION.SDK_INT < 29 || key == null || !group.matches(Regex("DIRECT-YL-[a-zA-Z0-9_-]{12}")) ||
                !key.matches(Regex("[a-zA-Z0-9_-]{43}")) || !serviceHandle.isNullOrEmpty()) {
                result.error(NearbyProtocol.REASON_PROTOCOL_ERROR, "Invalid Direct group parameters", null)
                return
            }
            direct.stopDiscovery(emitLost = false)
            result.success(direct.openPath(pathHandle, null, group, key, call.argument<Boolean>("groupOwner") == true))
            return
        }
        result.success(direct.openPath(pathHandle, serviceHandle))
    }

    private fun handleClosePath(call: MethodCall, result: MethodChannel.Result) {
        val pathHandle = call.argument<String>("pathHandle")
        if (pathHandle.isNullOrBlank()) {
            result.error("INVALID_ARGUMENT", "pathHandle is required", null)
            return
        }
        val existed = closePathEverywhere(pathHandle, emitClosed = true)
        if (!existed) events.emitPathClosed(pathHandle)
        result.success(true)
    }

    private fun closePathEverywhere(pathHandle: String, emitClosed: Boolean): Boolean {
        var existed = false
        // A hotspot start waiting in the quiesce/delay phase is part of the path:
        // cancel it (removing the runnable and bumping the generation) before
        // anything can open a new AP.
        if (cancelPendingHotspotStart(
                pathHandle = pathHandle,
                errorCode = NearbyProtocol.REASON_CANCELLED,
                message = "Hotspot start cancelled",
            )
        ) {
            existed = true
            if (emitClosed) events.emitPathClosed(pathHandle)
        }
        if (aware.closePath(pathHandle, emitClosed && !existed)) existed = true
        if (direct.closePath(pathHandle, emitClosed && !existed)) existed = true
        if (hotspot.closePath(pathHandle, emitClosed && !existed)) existed = true
        return existed
    }

    private fun handleLeaveDirectGroup(call: MethodCall, result: MethodChannel.Result) {
        val pathHandle = call.argument<String>("pathHandle")
        if (!pathHandle.isNullOrBlank()) {
            val existed = closePathEverywhere(pathHandle, emitClosed = true)
            if (!existed) events.emitPathClosed(pathHandle)
        } else {
            direct.leaveOwnedGroups()
        }
        result.success(true)
    }

    private fun handleStartHotspot(call: MethodCall, result: MethodChannel.Result) {
        val pathHandle = call.argument<String>("pathHandle")
        if (pathHandle.isNullOrBlank()) {
            result.error("INVALID_ARGUMENT", "pathHandle is required", null)
            return
        }
        if (pendingHotspotStart != null || hotspot.hasActivePath() ||
            aware.hasActivePath() || direct.hasActivePath() || direct.isReleasing()
        ) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_HOTSPOT, NearbyProtocol.REASON_BUSY)
            result.error(NearbyProtocol.REASON_BUSY, "Another temporary network path is active", null)
            return
        }
        val hostCapability = capabilities.check(NearbyProtocol.KEY_HOST_HOTSPOT)
        if (Build.VERSION.SDK_INT < 26 || !hostCapability.available) {
            val reason = hostCapability.reason ?: NearbyProtocol.REASON_UNSUPPORTED
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_HOTSPOT, reason)
            result.error(reason, "LocalOnlyHotspot unavailable", null)
            return
        }
        val operationIdArg = call.argument<String>("operationId")
        hotspotStartGeneration += 1
        val generation = hotspotStartGeneration
        val operationId = operationIdArg?.takeIf { it.isNotBlank() } ?: "hotspot-host-$generation"
        val tracked = trackResult(result)
        val pending = PendingHotspotStart(pathHandle, operationId, generation, tracked)
        // Reserve the single wireless slot BEFORE quiescing or scheduling anything.
        pendingHotspotStart = pending
        // LocalOnlyHotspot brings up an AP on the Wi-Fi radio. Wi-Fi Direct
        // discovery/service and Aware subscriptions can still hold P2P/Aware
        // interfaces busy (observed as HAL EBUSY on Huawei when the sender had
        // just been scanning), so pause those Wi-Fi radio users before starting
        // the AP. BLE advertising and GATT control transports are deliberately
        // left untouched: the authenticated control stream must survive the
        // hotspot transition.
        aware.stopSubscribing(emitLost = false)
        direct.stopDiscovery(emitLost = false)
        direct.stopAdvertising()
        val startRunnable = Runnable {
            if (pending.cancelled || pendingHotspotStart !== pending ||
                pending.generation != hotspotStartGeneration || disposed.get()
            ) {
                return@Runnable
            }
            pending.runnable = null
            pending.launched = true
            hotspot.startHotspot(pathHandle, operationId) { params, reason, detail ->
                if (pending.cancelled || pendingHotspotStart !== pending) {
                    // Ownership was lost after launch: reclaim whatever the late callback created.
                    return@startHotspot
                }
                finishPendingHotspotStart(pending)
                if (disposed.get()) {
                    tracked.completeError("DISPOSED", "Nearby plugin is disposed")
                } else if (params != null) {
                    tracked.completeSuccess(params)
                } else {
                    tracked.completeError(reason ?: NearbyProtocol.REASON_LINK_FAILED, detail ?: "Unable to start hotspot")
                }
            }
        }
        pending.runnable = startRunnable
        mainHandler.postDelayed(startRunnable, HOTSPOT_QUIESCE_DELAY_MS)
        val watchdog = Runnable {
            if (pending.cancelled || pendingHotspotStart !== pending ||
                pending.generation != hotspotStartGeneration || disposed.get()
            ) {
                return@Runnable
            }
            pending.cancelled = true
            pending.watchdog = null
            pending.runnable?.let { mainHandler.removeCallbacks(it) }
            pending.runnable = null
            hotspotStartGeneration += 1
            pendingHotspotStart = null
            if (pending.launched) {
                try {
                    hotspot.closePath(pathHandle, emitClosed = false)
                } catch (_: Throwable) {
                }
            }
            tracked.completeError(NearbyProtocol.REASON_TIMEOUT, "Hotspot start timed out")
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_HOTSPOT, NearbyProtocol.REASON_TIMEOUT)
        }
        pending.watchdog = watchdog
        mainHandler.postDelayed(watchdog, HOTSPOT_START_WATCHDOG_MS)
    }

    private fun handleStopHotspot(call: MethodCall, result: MethodChannel.Result) {
        val pathHandle = call.argument<String>("pathHandle")
        if (pathHandle.isNullOrBlank()) {
            result.error("INVALID_ARGUMENT", "pathHandle is required", null)
            return
        }
        if (cancelPendingHotspotStart(
                pathHandle = pathHandle,
                errorCode = NearbyProtocol.REASON_CANCELLED,
                message = "Hotspot start cancelled",
            )
        ) {
            events.emitPathClosed(pathHandle)
            result.success(true)
            return
        }
        val existed = hotspot.stopHotspot(pathHandle)
        if (!existed) events.emitPathClosed(pathHandle)
        result.success(true)
    }

    private fun handleJoinHotspot(call: MethodCall, result: MethodChannel.Result) {
        val pathHandle = call.argument<String>("pathHandle")
        val ssid = call.argument<String>("ssid")
        val passphrase = call.argument<String>("passphrase") ?: ""
        if (pathHandle.isNullOrBlank() || ssid == null) {
            result.error("INVALID_ARGUMENT", "pathHandle and ssid are required", null)
            return
        }
        if (pendingHotspotStart != null || hotspot.hasActivePath() ||
            aware.hasActivePath() || direct.hasActivePath() || direct.isReleasing()
        ) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_HOTSPOT, NearbyProtocol.REASON_BUSY)
            result.success(false)
            return
        }
        val operationId = call.argument<String>("operationId")
        val securityType = call.argument<String>("securityType")
        val remoteAddress = call.argument<String>("remoteAddress")
            ?: call.argument<String>("peerAddress")
        result.success(
            hotspot.joinHotspot(
                pathHandle = pathHandle,
                operationId = operationId,
                ssid = ssid,
                passphrase = passphrase,
                securityType = securityType,
                remoteAddress = remoteAddress,
            )
        )
    }

    private fun handleLeaveHotspot(call: MethodCall, result: MethodChannel.Result) {
        val pathHandle = call.argument<String>("pathHandle")
        if (pathHandle.isNullOrBlank()) {
            result.error("INVALID_ARGUMENT", "pathHandle is required", null)
            return
        }
        if (cancelPendingHotspotStart(
                pathHandle = pathHandle,
                errorCode = NearbyProtocol.REASON_CANCELLED,
                message = "Hotspot start cancelled",
            )
        ) {
            events.emitPathClosed(pathHandle)
            result.success(true)
            return
        }
        val existed = hotspot.leaveHotspot(pathHandle)
        if (!existed) events.emitPathClosed(pathHandle)
        result.success(true)
    }

    /**
     * Cancels the pending hotspot start (queued quiesce/delay or already handed to
     * the hotspot module). Always bumps the generation, removes callbacks and, if
     * the host request was already launched, closes the host state/reservation.
     * Completes the pending startHotspot result with [errorCode].
     */
    private fun cancelPendingHotspotStart(
        pathHandle: String?,
        errorCode: String,
        message: String,
    ): Boolean {
        val pending = pendingHotspotStart ?: return false
        if (pathHandle != null && pending.pathHandle != pathHandle) return false
        if (pending.cancelled) return true
        pending.cancelled = true
        pending.runnable?.let { mainHandler.removeCallbacks(it) }
        pending.runnable = null
        pending.watchdog?.let { mainHandler.removeCallbacks(it) }
        pending.watchdog = null
        hotspotStartGeneration += 1
        pendingHotspotStart = null
        if (pending.launched) {
            // Closes the HostState/reservation without events; late onStarted callbacks
            // carry a stale token and close the reservation they arrive with.
            try {
                hotspot.closePath(pending.pathHandle, emitClosed = false)
            } catch (_: Throwable) {
            }
        }
        pending.tracked.completeError(errorCode, message)
        return true
    }

    private fun finishPendingHotspotStart(pending: PendingHotspotStart) {
        pending.runnable?.let { mainHandler.removeCallbacks(it) }
        pending.runnable = null
        pending.watchdog?.let { mainHandler.removeCallbacks(it) }
        pending.watchdog = null
        if (pendingHotspotStart === pending) {
            pendingHotspotStart = null
            hotspotStartGeneration += 1
        }
    }

    // ---------------------------------------------------------------------
    // Capability change broadcasts and lifecycle
    // ---------------------------------------------------------------------

    private val stateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val action = intent?.action ?: return
            when (action) {
                BluetoothAdapter.ACTION_STATE_CHANGED,
                WifiManager.WIFI_STATE_CHANGED_ACTION,
                LocationManager.PROVIDERS_CHANGED_ACTION,
                WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION,
                WifiAwareManager.ACTION_WIFI_AWARE_STATE_CHANGED
                -> scheduleCapabilitiesChanged()
            }
        }
    }

    private fun registerStateReceiver() {
        try {
            val filter = IntentFilter().apply {
                addAction(BluetoothAdapter.ACTION_STATE_CHANGED)
                addAction(WifiManager.WIFI_STATE_CHANGED_ACTION)
                addAction(LocationManager.PROVIDERS_CHANGED_ACTION)
                addAction(WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION)
                if (Build.VERSION.SDK_INT >= 26) addAction(WifiAwareManager.ACTION_WIFI_AWARE_STATE_CHANGED)
            }
            if (Build.VERSION.SDK_INT >= 33) {
                appContext.registerReceiver(stateReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                appContext.registerReceiver(stateReceiver, filter)
            }
            receiverRegistered = true
        } catch (_: Throwable) {
            receiverRegistered = false
        }
    }

    private fun scheduleCapabilitiesChanged() {
        if (disposed.get() || capabilitiesChangePending) return
        capabilitiesChangePending = true
        mainHandler.postDelayed({
            capabilitiesChangePending = false
            if (!disposed.get()) events.emitCapabilitiesChanged()
        }, CAPABILITIES_DEBOUNCE_MS)
    }

    private fun registerActivityCallbacks() {
        val application = activity.application as? Application ?: return
        val callbacks = object : Application.ActivityLifecycleCallbacks {
            override fun onActivityCreated(created: Activity, savedInstanceState: Bundle?) {}
            override fun onActivityStarted(started: Activity) {}
            override fun onActivityResumed(resumed: Activity) {
                if (resumed === activity) scheduleCapabilitiesChanged()
            }
            override fun onActivityPaused(paused: Activity) {}
            override fun onActivityStopped(stopped: Activity) {
                if (stopped !== activity || disposed.get()) return
                // Losing foreground is an explicit cancellation trigger for an unfinished
                // hotspot start: remove the pending task and bump the generation so the
                // system never opens an AP afterwards.
                val pending = pendingHotspotStart ?: return
                if (cancelPendingHotspotStart(
                        pathHandle = pending.pathHandle,
                        errorCode = NearbyProtocol.REASON_CANCELLED,
                        message = "Activity left foreground",
                    )
                ) {
                    events.emitPathClosed(pending.pathHandle)
                }
            }
            override fun onActivitySaveInstanceState(saved: Activity, outState: Bundle) {}
            override fun onActivityDestroyed(destroyed: Activity) {
                if (destroyed === activity) dispose()
            }
        }
        try {
            application.registerActivityLifecycleCallbacks(callbacks)
            lifecycleCallbacks = callbacks
        } catch (_: Throwable) {
            lifecycleCallbacks = null
        }
    }

    fun dispose() {
        if (!disposed.compareAndSet(false, true)) return
        cancelPendingHotspotStart(
            pathHandle = null,
            errorCode = "DISPOSED",
            message = "Nearby plugin is disposed",
        )
        advertiseToken += 1
        scanToken += 1
        advertiseActiveSources.clear()
        scanActiveSources.clear()
        cancelScheduler()
        advertiseTimeout?.let { mainHandler.removeCallbacks(it) }
        advertiseTimeout = null
        scanTimeout?.let { mainHandler.removeCallbacks(it) }
        scanTimeout = null
        permissions.cancelPending()
        if (receiverRegistered) {
            receiverRegistered = false
            try {
                appContext.unregisterReceiver(stateReceiver)
            } catch (_: Throwable) {
            }
        }
        lifecycleCallbacks?.let { callbacks ->
            try {
                (activity.application as? Application)?.unregisterActivityLifecycleCallbacks(callbacks)
            } catch (_: Throwable) {
            }
        }
        lifecycleCallbacks = null
        try {
            ble.dispose()
        } catch (_: Throwable) {
        }
        try {
            aware.dispose()
        } catch (_: Throwable) {
        }
        try {
            direct.dispose()
        } catch (_: Throwable) {
        }
        try {
            hotspot.dispose()
        } catch (_: Throwable) {
        }
        // Complete every still-pending async MethodChannel result (hotspot start,
        // direct connect, permission request) so Dart never awaits a discarded callback.
        for (pending in pendingResults.toList()) {
            pending.completeError("DISPOSED", "Nearby plugin is disposed")
        }
        pendingResults.clear()
        try {
            methodChannel.setMethodCallHandler(null)
        } catch (_: Throwable) {
        }
        try {
            eventChannel.setStreamHandler(null)
        } catch (_: Throwable) {
        }
    }

    private fun safeSuccess(result: MethodChannel.Result, value: Any?) {
        try {
            result.success(value)
        } catch (_: Throwable) {
        }
    }

    private fun safeError(result: MethodChannel.Result, code: String, message: String?) {
        try {
            result.error(code, message, null)
        } catch (_: Throwable) {
        }
    }

    /** Accepts the StandardMessageCodec Uint8List form and a plain List<int> defensively. */
    private fun byteArrayArgument(value: Any?): ByteArray? {
        if (value is ByteArray) return value
        if (value is List<*>) {
            val out = ByteArray(value.size)
            for (index in value.indices) {
                val item = value[index] as? Number ?: return null
                val intValue = item.toInt()
                if (intValue !in 0..255) return null
                out[index] = intValue.toByte()
            }
            return out
        }
        return null
    }
}
