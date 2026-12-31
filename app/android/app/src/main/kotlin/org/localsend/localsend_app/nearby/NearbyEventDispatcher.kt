package org.localsend.localsend_app.nearby

import android.os.Handler
import io.flutter.plugin.common.EventChannel
import java.util.concurrent.atomic.AtomicReference

/**
 * Serializes every native event through the main looper so control bytes keep
 * their order and EventSink is only touched on the platform thread.
 */
class NearbyEventDispatcher(private val mainHandler: Handler) : EventChannel.StreamHandler {
    private val sink = AtomicReference<EventChannel.EventSink?>(null)
    private var lastCapabilitiesKey: String? = null

    /** Set by the plugin after construction; supplies the latest capability snapshot. */
    @Volatile
    var capabilitiesProvider: (() -> Map<String, Any?>)? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink.set(events)
        lastCapabilitiesKey = null
        emitCapabilitiesChanged(force = true)
    }

    override fun onCancel(arguments: Any?) {
        sink.set(null)
        lastCapabilitiesKey = null
    }

    fun emit(event: Map<String, Any?>) {
        mainHandler.post {
            val target = sink.get() ?: return@post
            try {
                target.success(event)
            } catch (_: Throwable) {
                // The Dart side may be shutting down; never crash the platform thread.
            }
        }
    }

    fun emitError(scope: String, code: String, message: String? = null) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "error"
        event["code"] = code
        if (!message.isNullOrBlank()) event["message"] = message
        event["scope"] = scope
        emit(event)
    }

    /**
     * Native advertising was accepted by the method call but a requested source
     * failed asynchronously (or stopped unexpectedly) and no advertising source
     * is running any more. Maps 1:1 to the Dart runtime's AdvertisingStartFailedEvent.
     */
    fun emitAdvertisingFailed(failure: String, source: String? = null, message: String? = null) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "advertisingStartFailed"
        event["failure"] = failure
        if (!source.isNullOrBlank()) event["source"] = source
        if (!message.isNullOrBlank()) event["message"] = message
        emit(event)
    }

    /**
     * Native scan was accepted by the method call but a source failed/stopped
     * asynchronously and no scan source is running any more. [generation] is the
     * Dart scan generation echoed from startScan. Maps 1:1 to ScanStartFailedEvent.
     */
    fun emitScanFailed(generation: Int, failure: String, source: String? = null, message: String? = null) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "scanStartFailed"
        event["generation"] = generation
        event["failure"] = failure
        if (!source.isNullOrBlank()) event["source"] = source
        if (!message.isNullOrBlank()) event["message"] = message
        emit(event)
    }

    fun emitObservation(
        source: String,
        sourceHandle: String,
        descriptor: ByteArray,
        displayName: String? = null,
        rssi: Int? = null,
        generation: Int? = null,
    ) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "observation"
        event["source"] = source
        event["sourceHandle"] = sourceHandle
        event["descriptor"] = descriptor.copyOf()
        if (!displayName.isNullOrBlank()) event["displayName"] = displayName
        if (rssi != null) event["rssi"] = rssi
        if (generation != null) event["generation"] = generation
        emit(event)
    }

    fun emitObservationLost(source: String, sourceHandle: String, generation: Int? = null) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "observationLost"
        event["source"] = source
        event["sourceHandle"] = sourceHandle
        if (generation != null) event["generation"] = generation
        emit(event)
    }

    fun emitControlOpened(
        transportId: String,
        tlsClient: Boolean,
        maxMessageSize: Int? = null,
        peerRef: String? = null,
    ) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "controlOpened"
        event["transportId"] = transportId
        event["tlsClient"] = tlsClient
        if (maxMessageSize != null && maxMessageSize > 0) event["maxMessageSize"] = maxMessageSize
        // Opaque native peer token (currently only Wi-Fi Aware control transports).
        // Additive field; older Dart decoders ignore it.
        if (!peerRef.isNullOrBlank()) event["peerRef"] = peerRef
        emit(event)
    }

    fun emitControlBytes(transportId: String, data: ByteArray) {
        if (data.isEmpty()) return
        emit(
            linkedMapOf(
                "type" to "controlBytes",
                "transportId" to transportId,
                "data" to data.copyOf(),
            )
        )
    }

    fun emitControlClosed(transportId: String, reason: String? = null) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "controlClosed"
        event["transportId"] = transportId
        if (!reason.isNullOrBlank()) event["reason"] = reason
        emit(event)
    }

    fun emitLinkReady(
        pathHandle: String,
        kind: String,
        host: String? = null,
        port: Int? = null,
        localAddress: String? = null,
        interfaceName: String? = null,
        networkRef: String? = null,
        operationId: String? = null,
        localIp: String? = null,
        securityType: String? = null,
        securityTypeCode: Int? = null,
        ssidVerified: Boolean? = null,
        remoteRouteVerified: Boolean? = null,
    ) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "linkReady"
        event["pathHandle"] = pathHandle
        event["kind"] = kind
        if (!host.isNullOrBlank()) event["host"] = host
        if (port != null) event["port"] = port
        if (!localAddress.isNullOrBlank()) event["localAddress"] = localAddress
        if (!interfaceName.isNullOrBlank()) event["interfaceName"] = interfaceName
        if (!networkRef.isNullOrBlank()) event["networkRef"] = networkRef
        if (!operationId.isNullOrBlank()) event["operationId"] = operationId
        if (!localIp.isNullOrBlank()) event["localIp"] = localIp
        if (!securityType.isNullOrBlank()) event["securityType"] = securityType
        if (securityTypeCode != null) event["securityTypeCode"] = securityTypeCode
        if (ssidVerified != null) event["ssidVerified"] = ssidVerified
        if (remoteRouteVerified != null) event["remoteRouteVerified"] = remoteRouteVerified
        emit(event)
    }

    /**
     * The join request was handed to the system (ConnectivityManager.requestNetwork).
     * This only proves the request was submitted; it is NOT proof that a system
     * authorization dialog is visible and NOT proof that a network is available.
     */
    fun emitJoinRequested(pathHandle: String, operationId: String, ssid: String, securityType: String) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "joinRequested"
        event["pathHandle"] = pathHandle
        event["kind"] = "hotspot"
        event["operationId"] = operationId
        event["ssid"] = ssid
        event["securityType"] = securityType
        emit(event)
    }

    /**
     * NetworkCallback reported a Network that is no longer the one the current evidence
     * (capabilities, link properties, ready state) belongs to. Old evidence has been
     * cleared; a fresh linkReady follows once the new Network satisfies every check.
     */
    fun emitJoinNetworkChanged(
        pathHandle: String,
        operationId: String,
        previousNetworkRef: String?,
        networkRef: String?,
    ) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "joinNetworkChanged"
        event["pathHandle"] = pathHandle
        event["kind"] = "hotspot"
        event["operationId"] = operationId
        if (!previousNetworkRef.isNullOrBlank()) event["previousNetworkRef"] = previousNetworkRef
        if (!networkRef.isNullOrBlank()) event["networkRef"] = networkRef
        emit(event)
    }

    /**
     * ConnectivityManager.NetworkCallback.onUnavailable: the system did not provide
     * a usable network. Distinct from an explicit user rejection.
     */
    fun emitJoinUnavailable(pathHandle: String, operationId: String, reason: String, detail: String? = null) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "joinUnavailable"
        event["pathHandle"] = pathHandle
        event["kind"] = "hotspot"
        event["operationId"] = operationId
        event["reason"] = reason
        if (!detail.isNullOrBlank()) event["detail"] = detail
        emit(event)
    }

    /** Diagnostic hotspot host lifecycle trace (never carries the passphrase). */
    fun emitHotspotState(
        pathHandle: String,
        operationId: String,
        phase: String,
        ssid: String? = null,
        securityType: String? = null,
        securityTypeCode: Int? = null,
        interfaceName: String? = null,
        localAddress: String? = null,
        networkRef: String? = null,
        candidates: List<String>? = null,
        ambiguous: Boolean? = null,
        reason: String? = null,
        detail: String? = null,
    ) {
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "hotspotState"
        event["pathHandle"] = pathHandle
        event["kind"] = "hotspot"
        event["operationId"] = operationId
        event["phase"] = phase
        if (!ssid.isNullOrBlank()) event["ssid"] = ssid
        if (!securityType.isNullOrBlank()) event["securityType"] = securityType
        if (securityTypeCode != null) event["securityTypeCode"] = securityTypeCode
        if (!interfaceName.isNullOrBlank()) event["interfaceName"] = interfaceName
        if (!localAddress.isNullOrBlank()) event["localAddress"] = localAddress
        if (!networkRef.isNullOrBlank()) event["networkRef"] = networkRef
        if (candidates != null) event["candidates"] = candidates
        if (ambiguous != null) event["ambiguous"] = ambiguous
        if (!reason.isNullOrBlank()) event["reason"] = reason
        if (!detail.isNullOrBlank()) event["detail"] = detail
        emit(event)
    }

    fun emitLinkFailed(pathHandle: String, kind: String, reason: String) {
        emit(
            linkedMapOf(
                "type" to "linkFailed",
                "pathHandle" to pathHandle,
                "kind" to kind,
                "reason" to reason,
            )
        )
    }

    fun emitPathClosed(pathHandle: String) {
        emit(linkedMapOf("type" to "pathClosed", "pathHandle" to pathHandle))
    }

    /**
     * Emits capabilitiesChanged only when the real capability snapshot changed
     * (or when [force] is set for a fresh EventChannel listener). Dart treats
     * this event as a network generation bump, so start/stop of advertising or
     * scanning must not emit it unless capabilities actually changed.
     */
    fun emitCapabilitiesChanged(force: Boolean = false) {
        val provider = capabilitiesProvider ?: return
        val snapshot = try {
            provider()
        } catch (_: Throwable) {
            return
        }
        val key = snapshot.toString()
        if (!force && key == lastCapabilitiesKey) return
        lastCapabilitiesKey = key
        val event = LinkedHashMap<String, Any?>()
        event["type"] = "capabilitiesChanged"
        event.putAll(snapshot)
        emit(event)
    }
}
