package org.localsend.localsend_app.nearby

import android.annotation.SuppressLint
import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.SoftApConfiguration
import android.net.wifi.WifiConfiguration
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import android.os.Handler
import android.os.SystemClock
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.util.Locale

/**
 * Temporary local-only hotspot adapter.
 *
 * Host: LocalOnlyHotspot (API 26+) with a held reservation. SSID/passphrase and the
 * real security type come from the reservation (SoftApConfiguration on API 30+,
 * WifiConfiguration fallback below). The AP interface and IPv4 address are proven by
 * diffing the system interface table and ConnectivityManager networks before/after
 * the reservation started; the result must be uniquely attributable, otherwise the
 * host fails instead of guessing a gateway or picking one of several private
 * addresses.
 *
 * Joiner: WifiNetworkSpecifier + NetworkRequest (API 29+) bound to this app via
 * requestNetwork. The specifier is built from the real securityType (WPA2 / WPA3 /
 * WPA2-WPA3 transition); unknown or open security types and malformed passphrases
 * fail as incompatible instead of falling back to an open network. Evidence is
 * aggregated per (pathHandle, operationId, Network): Wi-Fi transport, non-VPN, a
 * usable local IPv4 address, an interface name and applicable route evidence for
 * the peer domain (or the explicit remoteAddress hint). A different Network clears
 * all previous evidence immediately.
 */
@SuppressLint("MissingPermission")
class NearbyHotspot(
    context: Context,
    private val mainHandler: Handler,
    private val events: NearbyEventDispatcher,
    private val capabilities: NearbyCapabilities,
) {
    companion object {
        private const val HOST_TIMEOUT_MS = 15_000L
        // The coordinator grants up to 20 s for path setup plus 60 s for the
        // system Wi-Fi approval dialog; the native timeout must stay above
        // that combined budget so the coordinator remains the single owner of
        // the path deadline.
        private const val JOIN_TIMEOUT_MS = 85_000L
        private const val INTERFACE_POLL_MS = 250L
        private const val INTERFACE_CONFIRM_TIMEOUT_MS = 5_000L
    }

    private val appContext: Context = context.applicationContext
    private val wifiManager: WifiManager? = try {
        appContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    } catch (_: Throwable) {
        null
    }
    private val connectivityManager: ConnectivityManager? = try {
        appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    } catch (_: Throwable) {
        null
    }

    private class HostBaseline(
        val interfaces: Map<String, Set<String>>,
        val networkRefs: Set<String>,
    )

    private sealed class InterfaceProbe {
        data class Found(
            val interfaceName: String,
            val localAddress: String,
            val networkRef: String?,
            val candidates: List<String>,
        ) : InterfaceProbe()

        object Pending : InterfaceProbe()
        data class Ambiguous(val detail: String, val candidates: List<String>) : InterfaceProbe()
    }

    private data class HostCredentials(
        val ssid: String,
        val passphrase: String,
        val securityType: String,
        val securityTypeCode: Int?,
    )

    private class HostState(
        val pathHandle: String,
        val operationId: String,
        val token: Long,
    ) {
        var reservation: WifiManager.LocalOnlyHotspotReservation? = null
        var timeout: Runnable? = null
        var interfacePoll: Runnable? = null
        var closed: Boolean = false
        var ready: Boolean = false
        var ssid: String? = null
        var passphrase: String? = null
        var securityType: String? = null
        var securityTypeCode: Int? = null
        var interfaceName: String? = null
        var localAddress: String? = null
        var networkRef: String? = null
        var baseline: HostBaseline = HostBaseline(emptyMap(), emptySet())
        var callback: ((Map<String, Any?>?, String?, String?) -> Unit)? = null
        var pollDeadline: Long = 0L
    }

    private class JoinState(
        val pathHandle: String,
        val operationId: String,
        val token: Long,
        val ssid: String,
        val passphrase: String,
        val securityType: String,
        val remoteAddress: InetAddress?,
    ) {
        var callback: ConnectivityManager.NetworkCallback? = null
        var timeout: Runnable? = null
        var closed: Boolean = false
        var ready: Boolean = false
        var network: Network? = null
        var available: Boolean = false
        var capsOk: Boolean = false
        var linkProperties: LinkProperties? = null
        var ssidVerified: Boolean = false
        var readyNetworkRef: String? = null
    }

    private val hostStates = LinkedHashMap<String, HostState>()
    private val joinStates = LinkedHashMap<String, JoinState>()
    private var tokenSequence: Long = 0L

    // ---------------------------------------------------------------------
    // Public API (main thread)
    // ---------------------------------------------------------------------

    /**
     * Starts a LocalOnlyHotspot. [callback] is invoked on the main thread with
     * either the join parameters map or (null, reason, message). linkReady or
     * linkFailed is emitted alongside. [operationId] is echoed in every event
     * and in the result map; when blank a native one is generated.
     */
    fun startHotspot(
        pathHandle: String,
        operationId: String?,
        callback: (Map<String, Any?>?, String?, String?) -> Unit,
    ) {
        if (pathHandle.isBlank()) {
            callback(null, NearbyProtocol.REASON_PROTOCOL_ERROR, "Missing path handle")
            return
        }
        // Wi-Fi path concurrency: at most one temporary network at a time. Host and
        // join are mutually exclusive with each other and with a second path handle.
        if (hasActivePath()) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_HOTSPOT, NearbyProtocol.REASON_BUSY)
            callback(null, NearbyProtocol.REASON_BUSY, "Another temporary hotspot path is already active")
            return
        }
        val capability = capabilities.check(NearbyProtocol.KEY_HOST_HOTSPOT)
        val manager = wifiManager
        if (Build.VERSION.SDK_INT < 26 || !capability.available || manager == null) {
            val reason = capability.reason ?: NearbyProtocol.REASON_UNSUPPORTED
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_HOTSPOT, reason)
            callback(null, reason, "LocalOnlyHotspot unavailable")
            return
        }
        val token = ++tokenSequence
        val resolvedOperationId = operationId?.takeIf { it.isNotBlank() } ?: "hotspot-host-$token"
        val state = HostState(pathHandle, resolvedOperationId, token)
        state.callback = callback
        state.baseline = snapshotHostBaseline()
        hostStates[pathHandle] = state
        events.emitHotspotState(
            pathHandle = pathHandle,
            operationId = resolvedOperationId,
            phase = "requesting",
        )
        val timeout = Runnable {
            if (isHostActive(state, token) && !state.ready) {
                failHost(state, NearbyProtocol.REASON_TIMEOUT, "LocalOnlyHotspot timed out")
            }
        }
        state.timeout = timeout
        mainHandler.postDelayed(timeout, HOST_TIMEOUT_MS)
        val hotspotCallback = object : WifiManager.LocalOnlyHotspotCallback() {
            override fun onStarted(reservation: WifiManager.LocalOnlyHotspotReservation?) {
                mainHandler.post {
                    if (!isHostActive(state, token) || hostStates[pathHandle] !== state || reservation == null) {
                        // Late or stale callback: reclaim the reservation it carries.
                        try {
                            reservation?.close()
                        } catch (_: Throwable) {
                        }
                        return@post
                    }
                    handleHotspotStarted(state, reservation)
                }
            }

            override fun onFailed(reason: Int) {
                mainHandler.post {
                    if (!isHostActive(state, token) || hostStates[pathHandle] !== state) return@post
                    failHost(state, mapHotspotError(reason), "LocalOnlyHotspot failed ($reason)")
                }
            }

            override fun onStopped() {
                mainHandler.post {
                    if (!isHostActive(state, token) || hostStates[pathHandle] !== state) return@post
                    failHost(state, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, "LocalOnlyHotspot stopped")
                }
            }
        }
        try {
            manager.startLocalOnlyHotspot(hotspotCallback, mainHandler)
        } catch (t: Throwable) {
            failHost(state, mapThrowable(t), "Unable to start LocalOnlyHotspot")
        }
    }

    /** Explicit host teardown. Idempotent. */
    fun stopHotspot(pathHandle: String): Boolean {
        val state = hostStates[pathHandle] ?: return false
        closeHostExplicit(state)
        return true
    }

    /**
     * Starts joining a hotspot through a process-bound WifiNetworkSpecifier request.
     *
     * Returns true only when the system request was submitted; `joinRequested` is
     * emitted at that point. Evidence checks continue asynchronously and end in
     * linkReady or linkFailed. [securityType] is one of "wpa2", "wpa3",
     * "wpa2Wpa3"; "open" and "unknown" are rejected as incompatible. A missing
     * securityType is accepted only as a legacy fallback when a non-empty passphrase
     * is present (treated as "wpa2"); an empty passphrase without securityType is a
     * protocol error and is never treated as an open network.
     */
    fun joinHotspot(
        pathHandle: String,
        operationId: String?,
        ssid: String,
        passphrase: String,
        securityType: String?,
        remoteAddress: String?,
    ): Boolean {
        if (pathHandle.isBlank()) return false
        if (hasActivePath()) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_HOTSPOT, NearbyProtocol.REASON_BUSY)
            return false
        }
        val capability = capabilities.check(NearbyProtocol.KEY_JOIN_HOTSPOT)
        if (Build.VERSION.SDK_INT < 29 || !capability.available || connectivityManager == null) {
            events.emitLinkFailed(
                pathHandle,
                NearbyProtocol.KIND_HOTSPOT,
                capability.reason ?: NearbyProtocol.REASON_UNSUPPORTED,
            )
            return false
        }
        if (ssid.isEmpty() || ssid.toByteArray(Charsets.UTF_8).size > 32) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_HOTSPOT, NearbyProtocol.REASON_PROTOCOL_ERROR)
            return false
        }
        val resolvedSecurity = resolveJoinSecurity(pathHandle, securityType, passphrase)
        if (resolvedSecurity == null) {
            // resolveJoinSecurity already emitted the precise failure.
            return false
        }
        val request = try {
            val builder = WifiNetworkSpecifier.Builder().setSsid(ssid)
            when (resolvedSecurity) {
                NearbyProtocol.SECURITY_WPA2 -> builder.setWpa2Passphrase(passphrase)
                NearbyProtocol.SECURITY_WPA3 -> builder.setWpa3Passphrase(passphrase)
                NearbyProtocol.SECURITY_WPA2_WPA3 -> {
                    // WifiNetworkSpecifier has no separate transition builder method;
                    // WPA2-PSK is accepted by WPA2/WPA3 transition APs (LocalOnlyHotspot).
                    builder.setWpa2Passphrase(passphrase)
                }
                else -> {
                    events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_HOTSPOT, NearbyProtocol.REASON_PROTOCOL_ERROR)
                    return false
                }
            }
            val specifier = builder.build()
            NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .setNetworkSpecifier(specifier)
                .build()
        } catch (_: Throwable) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_HOTSPOT, NearbyProtocol.REASON_PROTOCOL_ERROR)
            return false
        }
        val token = ++tokenSequence
        val resolvedOperationId = operationId?.takeIf { it.isNotBlank() } ?: "hotspot-join-$token"
        val state = JoinState(
            pathHandle = pathHandle,
            operationId = resolvedOperationId,
            token = token,
            ssid = ssid,
            passphrase = passphrase,
            securityType = resolvedSecurity,
            remoteAddress = parseIpv4Literal(remoteAddress),
        )
        joinStates[pathHandle] = state
        val timeout = Runnable {
            if (isJoinActive(state, token) && !state.ready) {
                failJoin(state, NearbyProtocol.REASON_TIMEOUT, unregister = true)
            }
        }
        state.timeout = timeout
        mainHandler.postDelayed(timeout, JOIN_TIMEOUT_MS)
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                mainHandler.post {
                    if (!isJoinActive(state, token)) return@post
                    val previous = state.network
                    if (previous != null && previous != network) {
                        val previousRef = NearbyNet.networkRef(previous)
                        clearJoinEvidence(state)
                        state.network = network
                        state.available = true
                        val newRef = NearbyNet.networkRef(network)
                        events.emitJoinNetworkChanged(state.pathHandle, state.operationId, previousRef, newRef)
                    } else {
                        if (previous == null) state.network = network
                        state.available = true
                    }
                    evaluateJoin(state)
                }
            }

            override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) {
                mainHandler.post {
                    if (!isJoinActive(state, token)) return@post
                    // Aggregate only for the Network that is currently owned/available.
                    if (state.network != network || !state.available) return@post
                    val isWifi = networkCapabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                        !networkCapabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                    if (!isWifi) {
                        state.capsOk = false
                        if (state.ready) {
                            failJoin(state, NearbyProtocol.REASON_LINK_FAILED, unregister = true)
                        }
                        return@post
                    }
                    val wifiInfo = networkCapabilities.transportInfo as? WifiInfo
                    val advertisedSsid = try {
                        wifiInfo?.ssid
                    } catch (_: Throwable) {
                        null
                    }
                    if (isKnownSsid(advertisedSsid)) {
                        if (normalizeSsid(advertisedSsid!!) != state.ssid) {
                            // The system connected us to a different network.
                            failJoin(state, NearbyProtocol.REASON_PROTOCOL_ERROR, unregister = true)
                            return@post
                        }
                        state.ssidVerified = true
                    } else {
                        // SSID hidden/withheld by the platform: never reject on an empty value.
                        // Path identity is still verified end-to-end on the control channel.
                        state.ssidVerified = false
                    }
                    state.capsOk = true
                    evaluateJoin(state)
                }
            }

            override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                mainHandler.post {
                    if (!isJoinActive(state, token)) return@post
                    if (state.network != network || !state.available) return@post
                    state.linkProperties = linkProperties
                    evaluateJoin(state)
                }
            }

            override fun onLost(network: Network) {
                mainHandler.post {
                    if (!isJoinActive(state, token)) return@post
                    // onLost only affects the Network it names.
                    if (state.network == network) {
                        failJoin(state, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, unregister = true)
                    }
                }
            }

            override fun onUnavailable() {
                mainHandler.post {
                    if (!isJoinActive(state, token)) return@post
                    // onUnavailable means the system did not provide a usable network.
                    // It does not prove the user denied anything.
                    events.emitJoinUnavailable(
                        pathHandle = state.pathHandle,
                        operationId = state.operationId,
                        reason = NearbyProtocol.REASON_SYSTEM_UNAVAILABLE,
                        detail = "System did not provide the requested Wi-Fi network",
                    )
                    failJoin(state, NearbyProtocol.REASON_SYSTEM_UNAVAILABLE, unregister = true)
                }
            }
        }
        state.callback = callback
        return try {
            connectivityManager.requestNetwork(request, callback, mainHandler)
            events.emitJoinRequested(
                pathHandle = pathHandle,
                operationId = resolvedOperationId,
                ssid = ssid,
                securityType = resolvedSecurity,
            )
            true
        } catch (t: Throwable) {
            state.closed = true
            joinStates.remove(pathHandle)
            mainHandler.removeCallbacks(timeout)
            state.timeout = null
            state.callback = null
            val reason = when (t) {
                is SecurityException -> NearbyProtocol.REASON_PERMISSION_DENIED
                is IllegalArgumentException -> NearbyProtocol.REASON_PROTOCOL_ERROR
                is UnsupportedOperationException -> NearbyProtocol.REASON_UNSUPPORTED
                else -> NearbyProtocol.REASON_BUSY
            }
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_HOTSPOT, reason)
            false
        }
    }

    /** Explicit joiner teardown; unregisters only this app's request, keeping saved Wi-Fi. Idempotent. */
    fun leaveHotspot(pathHandle: String): Boolean {
        val join = joinStates[pathHandle]
        if (join != null) {
            leaveJoin(join, emitClosed = true)
            return true
        }
        val host = hostStates[pathHandle]
        if (host != null) {
            closeHostExplicit(host)
            return true
        }
        return false
    }

    fun hasPath(pathHandle: String): Boolean = hostStates.containsKey(pathHandle) || joinStates.containsKey(pathHandle)

    /** True while any LocalOnlyHotspot host or WifiNetworkSpecifier join path is active. */
    fun hasActivePath(): Boolean =
        hostStates.values.any { !it.closed } || joinStates.values.any { !it.closed }

    fun closePath(pathHandle: String, emitClosed: Boolean): Boolean {
        val join = joinStates[pathHandle]
        if (join != null) {
            leaveJoin(join, emitClosed)
            return true
        }
        val host = hostStates[pathHandle]
        if (host != null) {
            if (emitClosed) {
                closeHostExplicit(host)
            } else {
                closeHostSilently(host)
            }
            return true
        }
        return false
    }

    fun dispose() {
        for (state in hostStates.values.toList()) closeHostSilently(state)
        for (state in joinStates.values.toList()) leaveJoin(state, emitClosed = false)
        hostStates.clear()
        joinStates.clear()
    }

    // ---------------------------------------------------------------------
    // Join validation / evidence
    // ---------------------------------------------------------------------

    /**
     * Resolves the requested security type into a specifier-compatible value.
     * Emits linkFailed and returns null when the combination is incompatible.
     */
    private fun resolveJoinSecurity(pathHandle: String, securityType: String?, passphrase: String): String? {
        val raw = securityType?.trim()?.lowercase(Locale.US)
        val resolved = when {
            raw.isNullOrEmpty() -> {
                if (passphrase.isEmpty()) {
                    // Never treat a missing/unknown security type as an open network.
                    events.emitLinkFailed(
                        pathHandle,
                        NearbyProtocol.KIND_HOTSPOT,
                        NearbyProtocol.REASON_PROTOCOL_ERROR,
                    )
                    return null
                }
                // Legacy fallback: an explicit non-empty passphrase with no type is WPA2.
                NearbyProtocol.SECURITY_WPA2
            }
            raw == NearbyProtocol.SECURITY_WPA2 -> NearbyProtocol.SECURITY_WPA2
            raw == NearbyProtocol.SECURITY_WPA3 -> NearbyProtocol.SECURITY_WPA3
            raw == NearbyProtocol.SECURITY_WPA2_WPA3 ||
                raw == "wpa2_wpa3" || raw == "wpa2-wpa3" -> NearbyProtocol.SECURITY_WPA2_WPA3
            raw == NearbyProtocol.SECURITY_OPEN -> {
                // An open hotspot is not an acceptable temporary transfer network.
                events.emitLinkFailed(
                    pathHandle,
                    NearbyProtocol.KIND_HOTSPOT,
                    NearbyProtocol.REASON_UNSUPPORTED,
                )
                return null
            }
            raw == NearbyProtocol.SECURITY_UNKNOWN -> {
                events.emitLinkFailed(
                    pathHandle,
                    NearbyProtocol.KIND_HOTSPOT,
                    NearbyProtocol.REASON_PROTOCOL_ERROR,
                )
                return null
            }
            else -> {
                events.emitLinkFailed(
                    pathHandle,
                    NearbyProtocol.KIND_HOTSPOT,
                    NearbyProtocol.REASON_PROTOCOL_ERROR,
                )
                return null
            }
        }
        if (!isValidPassphrase(passphrase)) {
            events.emitLinkFailed(
                pathHandle,
                NearbyProtocol.KIND_HOTSPOT,
                NearbyProtocol.REASON_PROTOCOL_ERROR,
            )
            return null
        }
        return resolved
    }

    private fun isValidPassphrase(passphrase: String): Boolean {
        val printable = passphrase.length in 8..63 && passphrase.all { it.code in 32..126 }
        val hexKey = passphrase.length == 64 && passphrase.all { it in "0123456789abcdefABCDEF" }
        return printable || hexKey
    }

    private fun parseIpv4Literal(raw: String?): InetAddress? {
        val text = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val parts = text.split('.')
        if (parts.size != 4) return null
        val bytes = ByteArray(4)
        for (index in 0 until 4) {
            val part = parts[index]
            if (part.isEmpty() || part.length > 3 || !part.all { it in '0'..'9' }) return null
            val value = part.toIntOrNull() ?: return null
            if (value !in 0..255) return null
            bytes[index] = value.toByte()
        }
        return try {
            val parsed = InetAddress.getByAddress(bytes)
            if (parsed is Inet4Address && NearbyNet.isUsableIpv4(parsed)) parsed else null
        } catch (_: Throwable) {
            null
        }
    }

    private fun isKnownSsid(raw: String?): Boolean =
        !raw.isNullOrEmpty() && raw != "<unknown ssid>"

    private fun isJoinActive(state: JoinState, token: Long): Boolean =
        !state.closed && state.token == token && joinStates[state.pathHandle] === state

    private fun clearJoinEvidence(state: JoinState) {
        state.capsOk = false
        state.linkProperties = null
        state.ready = false
        state.readyNetworkRef = null
        state.ssidVerified = false
    }

    private fun evaluateJoin(state: JoinState) {
        if (!isJoinActive(state, state.token)) return
        val network = state.network ?: return
        if (!state.available || !state.capsOk) {
            // Transport/capability evidence was lost after linkReady: tell the owner.
            if (state.ready) failJoin(state, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, unregister = true)
            return
        }
        val linkProperties = state.linkProperties
        val interfaceName = linkProperties?.interfaceName?.takeIf { it.isNotBlank() }
        val localIp = linkProperties?.let { NearbyNet.pickIpv4(it) }
        val evidenceOk = linkProperties != null && interfaceName != null && localIp != null &&
            isSiteLocalIpv4(localIp) &&
            hasApplicableIpv4Route(linkProperties, interfaceName, localIp, state.remoteAddress)
        if (!evidenceOk) {
            if (state.ready) failJoin(state, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, unregister = true)
            return
        }
        if (state.ready) return
        // All evidence is present and belongs to this Network.
        val resolvedInterface = interfaceName!!
        val resolvedLocalIp = localIp!!
        state.ready = true
        state.readyNetworkRef = NearbyNet.networkRef(network)
        state.timeout?.let { mainHandler.removeCallbacks(it) }
        state.timeout = null
        // localAddress / localIp are strictly THIS device's local IPv4 on the joined network.
        // host is deliberately omitted: the peer endpoint comes from the peer's Ready message.
        events.emitLinkReady(
            pathHandle = state.pathHandle,
            kind = NearbyProtocol.KIND_HOTSPOT,
            host = null,
            localAddress = resolvedLocalIp,
            interfaceName = resolvedInterface,
            networkRef = state.readyNetworkRef,
            operationId = state.operationId,
            localIp = resolvedLocalIp,
            securityType = state.securityType,
            ssidVerified = state.ssidVerified,
            remoteRouteVerified = true,
        )
    }

    private fun isSiteLocalIpv4(address: String): Boolean = try {
        val parsed = InetAddress.getByName(address)
        parsed is Inet4Address && NearbyNet.isUsableIpv4(parsed) && parsed.isSiteLocalAddress
    } catch (_: Throwable) {
        false
    }

    /**
     * Route evidence applicable to the peer: when an explicit IPv4 remoteAddress is
     * known, a route on this interface must match that address (or be its IPv4 default
     * route); otherwise the route table must contain a connected route covering the
     * local address or an IPv4 default route on the joined interface.
     */
    private fun hasApplicableIpv4Route(
        lp: LinkProperties,
        interfaceName: String,
        localIp: String,
        remoteAddress: InetAddress?,
    ): Boolean {
        val local = try {
            InetAddress.getByName(localIp) as? Inet4Address
        } catch (_: Throwable) {
            null
        } ?: return false
        val routes = try {
            lp.routes
        } catch (_: Throwable) {
            null
        } ?: return false
        for (route in routes) {
            val routeInterface = try {
                route.getInterface()
            } catch (_: Throwable) {
                null
            }
            if (!routeInterface.isNullOrBlank() && routeInterface != interfaceName) continue
            val destination = try {
                route.getDestination()
            } catch (_: Throwable) {
                null
            }
            if (destination != null && destination.getAddress() !is Inet4Address) continue
            val isDefault = try {
                route.isDefaultRoute
            } catch (_: Throwable) {
                false
            }
            if (remoteAddress is Inet4Address) {
                if (isDefault) return true
                if (destination != null && destination.contains(remoteAddress)) return true
            } else {
                if (isDefault) return true
                if (destination != null && destination.contains(local)) return true
            }
        }
        return false
    }

    private fun failJoin(state: JoinState, reason: String, unregister: Boolean) {
        if (state.closed) return
        state.closed = true
        if (joinStates[state.pathHandle] === state) joinStates.remove(state.pathHandle)
        state.timeout?.let { mainHandler.removeCallbacks(it) }
        state.timeout = null
        clearJoinEvidence(state)
        state.network = null
        state.available = false
        val callback = state.callback
        state.callback = null
        if (callback != null && unregister) {
            try {
                connectivityManager?.unregisterNetworkCallback(callback)
            } catch (_: Throwable) {
            }
        }
        events.emitLinkFailed(state.pathHandle, NearbyProtocol.KIND_HOTSPOT, reason)
    }

    private fun leaveJoin(state: JoinState, emitClosed: Boolean) {
        if (state.closed) return
        state.closed = true
        if (joinStates[state.pathHandle] === state) joinStates.remove(state.pathHandle)
        state.timeout?.let { mainHandler.removeCallbacks(it) }
        state.timeout = null
        clearJoinEvidence(state)
        state.network = null
        state.available = false
        val callback = state.callback
        state.callback = null
        if (callback != null) {
            try {
                connectivityManager?.unregisterNetworkCallback(callback)
            } catch (_: Throwable) {
            }
        }
        if (emitClosed) events.emitPathClosed(state.pathHandle)
    }

    // ---------------------------------------------------------------------
    // Host internals
    // ---------------------------------------------------------------------

    private fun isHostActive(state: HostState, token: Long): Boolean =
        !state.closed && state.token == token

    private fun snapshotHostBaseline(): HostBaseline {
        val refs = LinkedHashSet<String>()
        try {
            val cm = connectivityManager
            if (cm != null) {
                for (network in cm.allNetworks) {
                    NearbyNet.networkRef(network)?.let { refs.add(it) }
                }
            }
        } catch (_: Throwable) {
        }
        return HostBaseline(NearbyNet.snapshotIpv4Interfaces(), refs)
    }

    private fun handleHotspotStarted(state: HostState, reservation: WifiManager.LocalOnlyHotspotReservation) {
        state.reservation = reservation
        val credentials = extractCredentials(reservation)
        if (credentials == null) {
            failHost(state, NearbyProtocol.REASON_PERMISSION_DENIED, "Hotspot credentials unavailable")
            return
        }
        when (credentials.securityType) {
            NearbyProtocol.SECURITY_WPA2,
            NearbyProtocol.SECURITY_WPA3,
            NearbyProtocol.SECURITY_WPA2_WPA3 -> {
                if (!isValidPassphrase(credentials.passphrase)) {
                    failHost(state, NearbyProtocol.REASON_PROTOCOL_ERROR, "Invalid hotspot passphrase")
                    return
                }
            }
            NearbyProtocol.SECURITY_OPEN -> {
                // Unexpected open AP: refuse instead of advertising unprotected credentials.
                failHost(state, NearbyProtocol.REASON_UNSUPPORTED, "Refusing open hotspot")
                return
            }
            else -> {
                failHost(state, NearbyProtocol.REASON_UNSUPPORTED, "Unsupported hotspot security type")
                return
            }
        }
        state.ssid = credentials.ssid
        state.passphrase = credentials.passphrase
        state.securityType = credentials.securityType
        state.securityTypeCode = credentials.securityTypeCode
        events.emitHotspotState(
            pathHandle = state.pathHandle,
            operationId = state.operationId,
            phase = "started",
            ssid = credentials.ssid,
            securityType = credentials.securityType,
            securityTypeCode = credentials.securityTypeCode,
        )
        startInterfacePolling(state)
    }

    private fun extractCredentials(reservation: WifiManager.LocalOnlyHotspotReservation): HostCredentials? {
        var ssid: String? = null
        var passphrase: String? = null
        var securityType: String? = null
        var securityTypeCode: Int? = null
        if (Build.VERSION.SDK_INT >= 30) {
            try {
                val softAp = reservation.softApConfiguration
                if (softAp != null) {
                    ssid = softAp.ssid
                    passphrase = softAp.passphrase
                    val rawType = softAp.securityType
                    securityTypeCode = rawType
                    securityType = mapSoftApSecurityType(rawType)
                }
            } catch (_: Throwable) {
            }
        }
        if (ssid.isNullOrEmpty() || securityType == null || securityType == NearbyProtocol.SECURITY_UNKNOWN) {
            try {
                @Suppress("DEPRECATION")
                val configuration = reservation.wifiConfiguration
                if (configuration != null) {
                    if (ssid.isNullOrEmpty()) ssid = configuration.SSID
                    if (passphrase.isNullOrEmpty()) passphrase = configuration.preSharedKey
                    if (securityType == null || securityType == NearbyProtocol.SECURITY_UNKNOWN) {
                        securityType = inferLegacySecurityType(configuration, stripQuotes(passphrase ?: ""))
                    }
                }
            } catch (_: Throwable) {
            }
        }
        if (ssid.isNullOrEmpty()) return null
        val cleanSsid = stripQuotes(ssid)
        if (cleanSsid.isEmpty()) return null
        val cleanPassphrase = stripQuotes(passphrase ?: "")
        return HostCredentials(
            ssid = cleanSsid,
            passphrase = cleanPassphrase,
            securityType = securityType ?: NearbyProtocol.SECURITY_UNKNOWN,
            securityTypeCode = securityTypeCode,
        )
    }

    private fun mapSoftApSecurityType(rawType: Int): String = when (rawType) {
        SoftApConfiguration.SECURITY_TYPE_OPEN -> NearbyProtocol.SECURITY_OPEN
        SoftApConfiguration.SECURITY_TYPE_WPA2_PSK -> NearbyProtocol.SECURITY_WPA2
        SoftApConfiguration.SECURITY_TYPE_WPA3_SAE -> NearbyProtocol.SECURITY_WPA3
        SoftApConfiguration.SECURITY_TYPE_WPA3_SAE_TRANSITION -> NearbyProtocol.SECURITY_WPA2_WPA3
        else -> NearbyProtocol.SECURITY_UNKNOWN
    }

    /**
     * API 26-29 fallback. LocalOnlyHotspot on these releases only used WPA2-PSK or open.
     * A non-empty passphrase therefore identifies WPA2; an empty passphrase is only
     * "open" when the configuration has no key management bits, otherwise unknown.
     */
    @Suppress("DEPRECATION")
    private fun inferLegacySecurityType(configuration: WifiConfiguration, passphrase: String): String {
        if (passphrase.isNotEmpty()) return NearbyProtocol.SECURITY_WPA2
        val keyMgmt = try {
            configuration.allowedKeyManagement
        } catch (_: Throwable) {
            null
        } ?: return NearbyProtocol.SECURITY_UNKNOWN
        val hasAny = (0 until keyMgmt.size()).any { keyMgmt.get(it) }
        return if (hasAny) NearbyProtocol.SECURITY_UNKNOWN else NearbyProtocol.SECURITY_OPEN
    }

    private fun startInterfacePolling(state: HostState) {
        state.pollDeadline = SystemClock.elapsedRealtime() + INTERFACE_CONFIRM_TIMEOUT_MS
        val poll = object : Runnable {
            override fun run() {
                if (!isHostActive(state, state.token) || state.ready) return
                if (hostStates[state.pathHandle] !== state) return
                when (val probe = evaluateHotspotInterface(state.baseline)) {
                    is InterfaceProbe.Found -> {
                        events.emitHotspotState(
                            pathHandle = state.pathHandle,
                            operationId = state.operationId,
                            phase = "interfaceDiff",
                            interfaceName = probe.interfaceName,
                            localAddress = probe.localAddress,
                            networkRef = probe.networkRef,
                            candidates = probe.candidates,
                            ambiguous = false,
                        )
                        completeHost(state, probe.interfaceName, probe.localAddress, probe.networkRef)
                    }
                    is InterfaceProbe.Ambiguous -> {
                        events.emitHotspotState(
                            pathHandle = state.pathHandle,
                            operationId = state.operationId,
                            phase = "interfaceDiff",
                            candidates = probe.candidates,
                            ambiguous = true,
                            reason = NearbyProtocol.REASON_INTERFACE_AMBIGUOUS,
                            detail = probe.detail,
                        )
                        failHost(state, NearbyProtocol.REASON_INTERFACE_AMBIGUOUS, probe.detail)
                    }
                    InterfaceProbe.Pending -> {
                        if (SystemClock.elapsedRealtime() >= state.pollDeadline) {
                            failHost(state, NearbyProtocol.REASON_TIMEOUT, "Unable to determine hotspot interface")
                            return
                        }
                        mainHandler.postDelayed(this, INTERFACE_POLL_MS)
                    }
                }
            }
        }
        state.interfacePoll = poll
        poll.run()
    }

    private fun siteLocalIpv4(lp: LinkProperties): List<String> {
        val out = ArrayList<String>()
        val addresses = try {
            lp.linkAddresses
        } catch (_: Throwable) {
            emptyList()
        }
        for (linkAddress in addresses) {
            val address = try {
                linkAddress.address
            } catch (_: Throwable) {
                null
            } ?: continue
            if (address !is Inet4Address) continue
            if (!NearbyNet.isUsableIpv4(address)) continue
            if (!address.isSiteLocalAddress) continue
            val host = address.hostAddress?.let { NearbyNet.stripScope(it) } ?: continue
            if (!out.contains(host)) out.add(host)
        }
        return out
    }

    private fun describeCandidates(map: Map<String, Collection<String>>): List<String> {
        val out = ArrayList<String>()
        for ((iface, addrs) in map) {
            for (addr in addrs) out.add("$iface=$addr")
        }
        return out
    }

    private fun isWifiLikeInterface(name: String): Boolean =
        name.startsWith("wlan") || name.startsWith("swlan") || name.startsWith("softap") ||
            name.startsWith("ap") || name.startsWith("wl")

    /**
     * Attributes the AP interface/address from system facts only. Any ambiguity
     * (several new interfaces, several private IPv4 addresses on one interface,
     * conflicting sources, a new non-Wi-Fi interface) fails instead of guessing.
     */
    private fun evaluateHotspotInterface(baseline: HostBaseline): InterfaceProbe {
        val cmCandidates = LinkedHashMap<String, LinkedHashSet<String>>()
        val cmNetworkRefByInterface = HashMap<String, String>()
        val cm = connectivityManager
        if (cm != null) {
            val networks = try {
                cm.allNetworks
            } catch (_: Throwable) {
                emptyArray<Network>()
            }
            for (network in networks) {
                val ref = NearbyNet.networkRef(network)
                    ?: continue
                if (baseline.networkRefs.contains(ref)) continue
                val caps = try {
                    cm.getNetworkCapabilities(network)
                } catch (_: Throwable) {
                    null
                } ?: continue
                if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
                // A new internet-capable network is a station (re)connection, not our AP.
                if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) continue
                val lp = try {
                    cm.getLinkProperties(network)
                } catch (_: Throwable) {
                    null
                } ?: continue
                val iface = lp.interfaceName ?: continue
                if (iface == "lo" || isNonHotspotPrefix(iface)) continue
                val addrs = siteLocalIpv4(lp)
                if (addrs.isEmpty()) {
                    continue
                }
                cmCandidates.getOrPut(iface) { LinkedHashSet() }.addAll(addrs)
                cmNetworkRefByInterface[iface] = ref
            }
        }

        val niCandidates = LinkedHashMap<String, LinkedHashSet<String>>()
        try {
            val enumeration = NetworkInterface.getNetworkInterfaces()
            if (enumeration != null) {
                while (enumeration.hasMoreElements()) {
                    val iface = enumeration.nextElement()
                    val name = iface.name
                    if (!iface.isUp || iface.isLoopback || iface.isVirtual) continue
                    if (isNonHotspotPrefix(name)) continue
                    val current = LinkedHashSet<String>()
                    try {
                        for (info in iface.interfaceAddresses) {
                            val addr = info.address
                            if (addr !is Inet4Address) continue
                            if (!NearbyNet.isUsableIpv4(addr) || !addr.isSiteLocalAddress) continue
                            val host = addr.hostAddress?.let { NearbyNet.stripScope(it) } ?: continue
                            current.add(host)
                        }
                    } catch (_: Throwable) {
                    }
                    val base = baseline.interfaces[name] ?: emptySet()
                    val changed = current.filter { !base.contains(it) }
                    if (changed.isNotEmpty()) {
                        val set = LinkedHashSet<String>()
                        set.addAll(changed)
                        niCandidates[name] = set
                    }
                }
            }
        } catch (_: Throwable) {
        }

        if (cmCandidates.size > 1) {
            return InterfaceProbe.Ambiguous(
                "Multiple new Wi-Fi interfaces after hotspot start",
                describeCandidates(cmCandidates),
            )
        }
        if (cmCandidates.size == 1) {
            val cmEntry = cmCandidates.entries.first()
            val cmInterface = cmEntry.key
            val cmAddrs = cmEntry.value
            if (cmAddrs.size > 1) {
                return InterfaceProbe.Ambiguous(
                    "Multiple private IPv4 addresses on $cmInterface",
                    describeCandidates(cmCandidates),
                )
            }
            if (niCandidates.isNotEmpty()) {
                if (niCandidates.size > 1) {
                    val all = LinkedHashSet<String>()
                    all.addAll(describeCandidates(cmCandidates))
                    all.addAll(describeCandidates(niCandidates))
                    return InterfaceProbe.Ambiguous(
                        "Multiple new or changed IPv4 interfaces after hotspot start",
                        all.toList(),
                    )
                }
                val niEntry = niCandidates.entries.first()
                if (niEntry.key != cmInterface) {
                    val all = LinkedHashSet<String>()
                    all.addAll(describeCandidates(cmCandidates))
                    all.addAll(describeCandidates(niCandidates))
                    return InterfaceProbe.Ambiguous(
                        "ConnectivityManager interface $cmInterface conflicts with interface diff ${niEntry.key}",
                        all.toList(),
                    )
                }
                if (niEntry.value.size > 1 || niEntry.value.any { it != cmAddrs.first() }) {
                    return InterfaceProbe.Ambiguous(
                        "Address evidence for $cmInterface disagrees between sources",
                        describeCandidates(niCandidates),
                    )
                }
            }
            val networkRef = cmNetworkRefByInterface[cmInterface]
                ?: NearbyNet.networkRef(NearbyNet.findNetworkByInterface(cm, cmInterface))
            return InterfaceProbe.Found(
                interfaceName = cmInterface,
                localAddress = cmAddrs.first(),
                networkRef = networkRef,
                candidates = describeCandidates(cmCandidates),
            )
        }

        // No ConnectivityManager AP candidate: rely on a uniquely changed interface.
        if (niCandidates.size > 1) {
            return InterfaceProbe.Ambiguous(
                "Multiple new or changed IPv4 interfaces after hotspot start",
                describeCandidates(niCandidates),
            )
        }
        if (niCandidates.size == 1) {
            val entry = niCandidates.entries.first()
            if (!isWifiLikeInterface(entry.key)) {
                return InterfaceProbe.Ambiguous(
                    "Non-Wi-Fi interface changed after hotspot start: ${entry.key}",
                    describeCandidates(niCandidates),
                )
            }
            if (entry.value.size > 1) {
                return InterfaceProbe.Ambiguous(
                    "Multiple private IPv4 addresses on ${entry.key}",
                    describeCandidates(niCandidates),
                )
            }
            val networkRef = NearbyNet.networkRef(NearbyNet.findNetworkByInterface(cm, entry.key))
            return InterfaceProbe.Found(
                interfaceName = entry.key,
                localAddress = entry.value.first(),
                networkRef = networkRef,
                candidates = describeCandidates(niCandidates),
            )
        }
        // Neither source yields a unique candidate yet; the confirm deadline decides
        // when waiting becomes a timeout failure.
        return InterfaceProbe.Pending
    }

    private fun isNonHotspotPrefix(name: String): Boolean {
        return name == "lo" || name.startsWith("p2p") || name.startsWith("tun") ||
            name.startsWith("rmnet") || name.startsWith("ccmni") || name.startsWith("dummy") ||
            name.startsWith("sit") || name.startsWith("ip6tnl") || name.startsWith("wg")
    }

    private fun completeHost(
        state: HostState,
        interfaceName: String,
        localAddress: String,
        networkRef: String?,
    ) {
        if (state.closed || state.ready) return
        state.ready = true
        state.interfaceName = interfaceName
        state.localAddress = localAddress
        state.networkRef = networkRef
        state.timeout?.let { mainHandler.removeCallbacks(it) }
        state.timeout = null
        state.interfacePoll?.let { mainHandler.removeCallbacks(it) }
        state.interfacePoll = null
        events.emitHotspotState(
            pathHandle = state.pathHandle,
            operationId = state.operationId,
            phase = "ready",
            ssid = state.ssid,
            securityType = state.securityType,
            securityTypeCode = state.securityTypeCode,
            interfaceName = interfaceName,
            localAddress = localAddress,
            networkRef = networkRef,
        )
        // host is omitted: localAddress is this device's AP address, not a peer endpoint.
        events.emitLinkReady(
            pathHandle = state.pathHandle,
            kind = NearbyProtocol.KIND_HOTSPOT,
            host = null,
            localAddress = localAddress,
            interfaceName = interfaceName,
            networkRef = networkRef,
            operationId = state.operationId,
            localIp = localAddress,
            securityType = state.securityType,
            securityTypeCode = state.securityTypeCode,
        )
        val callback = state.callback
        state.callback = null
        val params = LinkedHashMap<String, Any?>()
        params["ssid"] = state.ssid ?: ""
        params["passphrase"] = state.passphrase ?: ""
        params["securityType"] = state.securityType ?: NearbyProtocol.SECURITY_UNKNOWN
        state.securityTypeCode?.let { params["securityTypeCode"] = it }
        params["localAddress"] = localAddress
        params["localIp"] = localAddress
        params["interfaceName"] = interfaceName
        params["operationId"] = state.operationId
        if (!networkRef.isNullOrBlank()) params["networkRef"] = networkRef
        callback?.invoke(params, null, null)
    }

    private fun failHost(state: HostState, reason: String, message: String) {
        if (state.closed) return
        state.closed = true
        if (hostStates[state.pathHandle] === state) hostStates.remove(state.pathHandle)
        cancelHostTimers(state)
        val reservation = state.reservation
        state.reservation = null
        if (reservation != null) {
            try {
                reservation.close()
            } catch (_: Throwable) {
            }
        }
        events.emitHotspotState(
            pathHandle = state.pathHandle,
            operationId = state.operationId,
            phase = "failed",
            reason = reason,
            detail = message,
        )
        events.emitLinkFailed(state.pathHandle, NearbyProtocol.KIND_HOTSPOT, reason)
        val callback = state.callback
        state.callback = null
        callback?.invoke(null, reason, message)
    }

    private fun closeHostExplicit(state: HostState) {
        if (state.closed) return
        state.closed = true
        if (hostStates[state.pathHandle] === state) hostStates.remove(state.pathHandle)
        cancelHostTimers(state)
        val reservation = state.reservation
        state.reservation = null
        if (reservation != null) {
            try {
                reservation.close()
            } catch (_: Throwable) {
            }
        }
        events.emitHotspotState(
            pathHandle = state.pathHandle,
            operationId = state.operationId,
            phase = "stopped",
        )
        val callback = state.callback
        state.callback = null
        callback?.invoke(null, NearbyProtocol.REASON_CANCELLED, "Hotspot stopped")
        events.emitPathClosed(state.pathHandle)
    }

    private fun closeHostSilently(state: HostState) {
        if (state.closed) return
        state.closed = true
        hostStates.remove(state.pathHandle)
        cancelHostTimers(state)
        val reservation = state.reservation
        state.reservation = null
        if (reservation != null) {
            try {
                reservation.close()
            } catch (_: Throwable) {
            }
        }
        state.callback = null
    }

    private fun cancelHostTimers(state: HostState) {
        state.timeout?.let { mainHandler.removeCallbacks(it) }
        state.timeout = null
        state.interfacePoll?.let { mainHandler.removeCallbacks(it) }
        state.interfacePoll = null
    }

    private fun mapHotspotError(reason: Int): String = when (reason) {
        WifiManager.LocalOnlyHotspotCallback.ERROR_NO_CHANNEL -> NearbyProtocol.REASON_BUSY
        WifiManager.LocalOnlyHotspotCallback.ERROR_INCOMPATIBLE_MODE -> NearbyProtocol.REASON_UNSUPPORTED
        WifiManager.LocalOnlyHotspotCallback.ERROR_TETHERING_DISALLOWED -> NearbyProtocol.REASON_DISABLED
        WifiManager.LocalOnlyHotspotCallback.ERROR_GENERIC -> NearbyProtocol.REASON_BUSY
        else -> NearbyProtocol.REASON_LINK_FAILED
    }

    private fun mapThrowable(t: Throwable): String = when (t) {
        is SecurityException -> NearbyProtocol.REASON_PERMISSION_DENIED
        is UnsupportedOperationException -> NearbyProtocol.REASON_UNSUPPORTED
        is IllegalStateException -> NearbyProtocol.REASON_BUSY
        else -> NearbyProtocol.REASON_LINK_FAILED
    }

    private fun stripQuotes(value: String): String {
        if (value.length >= 2 && value.startsWith("\"") && value.endsWith("\"")) {
            return value.substring(1, value.length - 1)
        }
        return value
    }

    private fun normalizeSsid(raw: String): String = stripQuotes(raw)
}
