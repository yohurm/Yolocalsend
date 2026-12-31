package org.localsend.localsend_app.nearby

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.wifi.WpsInfo
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pDevice
import android.net.wifi.p2p.WifiP2pDeviceList
import android.net.wifi.p2p.WifiP2pGroup
import android.net.wifi.p2p.WifiP2pInfo
import android.net.wifi.p2p.WifiP2pManager
import android.net.wifi.p2p.nsd.WifiP2pDnsSdServiceInfo
import android.net.wifi.p2p.nsd.WifiP2pDnsSdServiceRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import java.net.BindException
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.security.SecureRandom
import java.util.ArrayDeque
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Wi-Fi Direct adapter.
 *
 * Discovery:
 *  - advertises one random DNS-SD instance of _yolocal._tcp with TXT v/role/caps/rid;
 *  - discovers through WifiP2pDnsSdServiceRequest and joins the service + TXT callbacks by
 *    (deviceAddress, instanceName). Plain peers from discoverPeers/requestPeers are counted
 *    for capability awareness only and are never emitted as targets.
 * Control / group:
 *  - connectControl(directTcp) and openDirectGroup both form (or adopt) a P2P group via
 *    connect(WPS PBC), confirm groupFormed/role/groupOwnerAddress/interface with
 *    requestConnectionInfo + requestGroupInfo, then open the restricted control TCP port 53318:
 *    the group owner listens on the group interface address, the client connects to
 *    groupOwnerAddress:53318. The resulting byte stream is exposed as a directTcp transport.
 *  - while advertising, an inbound group formed by a remote initiator is picked up
 *    automatically ("system local connection") and its control socket is opened so the
 *    control handshake can start before Dart has opened a named path.
 *  - openDirectGroup adopts an existing control-only / inbound link (same peer or single link)
 *    and emits linkReady with the socket's actual host/local addresses, port 53318, the group
 *    interface and the Network handle when resolvable.
 * Ownership:
 *  - the group is only removed when this app created it: the group snapshot taken before our
 *    connect/arm is compared with the resulting group's networkId/networkName/interface, and
 *    a group that already existed is never touched.
 */
@SuppressLint("MissingPermission")
class NearbyDirect(
    context: Context,
    private val mainHandler: Handler,
    private val events: NearbyEventDispatcher,
    private val capabilities: NearbyCapabilities,
    private val ids: NearbyIds,
) {
    companion object {
        private const val TAG = "NearbyDirect"
        private const val MAX_SERVICES = 64
        private const val OBSERVATION_INTERVAL_MS = 500L
        private const val PATH_TIMEOUT_MS = 20_000L
        private const val TCP_CONNECT_TIMEOUT_MS = 5_000
        private const val POLL_INTERVAL_MS = 400L
        private const val HEALTH_INTERVAL_MS = 2_000L
        // A single transient negative from requestConnectionInfo must not tear down a healthy group.
        private const val HEALTH_FAILURE_THRESHOLD = 2
        private const val MAX_EXTRA_TRANSPORTS = 8
        private const val MAX_OUTGOING_BYTES = 512 * 1024
        // Upper bound for waiting on WifiP2pManager.removeGroup's result before the
        // wireless slot is considered released.
        private const val GROUP_RELEASE_TIMEOUT_MS = 1_500L
        // Inbound read-loop backpressure: stop reading from the socket when this many
        // bytes are still queued for the main-thread event dispatcher.
        private const val MAX_INCOMING_BYTES = 256 * 1024
    }

    private data class DirectServiceKey(val address: String, val instance: String)

    private class DirectServiceRecord(
        val address: String,
        val instance: String,
    ) {
        var device: WifiP2pDevice? = null
        var registrationType: String? = null
        var txt: Map<String, String>? = null
        var lastEmitted: Long = 0L
    }

    private class DirectPath(
        val linkId: String,
        var pathHandle: String?,
        var serviceHandle: String?,
        var deviceAddress: String?,
        var instanceName: String?,
        val channel: WifiP2pManager.Channel,
        val channelGeneration: Long,
        var transportId: String?,
    ) {
        var closed: Boolean = false
        var stage: Int = 0 // 0 = negotiating, 1 = group formed, 2 = control socket ready
        var timeout: Runnable? = null
        var poll: Runnable? = null
        var health: Runnable? = null
        var healthMisses: Int = 0
        var configuredGroup: String? = null
        var createGroup = false
        var baselineExisted: Boolean = false
        var baselineNetworkId: Int? = null
        var baselineNetworkName: String? = null
        var baselineInterface: String? = null
        var connectRequested: Boolean = false
        var connectAccepted: Boolean = false
        var createdByUs: Boolean = false
        var isGroupOwner: Boolean = false
        var groupNetworkName: String? = null
        var interfaceName: String? = null
        var groupOwnerAddress: InetAddress? = null
        var localAddress: String? = null
        var networkRef: String? = null
        var serverSocket: ServerSocket? = null
        var pendingSocket: Socket? = null
        var transportCreated: Boolean = false
        var peerHost: String? = null
        var socketLocalAddress: String? = null
        var linkReadyEmitted: Boolean = false
        val extraTransportIds = LinkedHashSet<String>()
    }

    private val appContext: Context = context.applicationContext
    private val manager: WifiP2pManager? = try {
        appContext.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager
    } catch (_: Throwable) {
        null
    }
    private val connectivityManager: ConnectivityManager? = try {
        appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    } catch (_: Throwable) {
        null
    }
    private val ioExecutor: ExecutorService = Executors.newCachedThreadPool { runnable ->
        Thread(runnable, "yolocal-nearby-direct").apply { isDaemon = true }
    }
    private val random = SecureRandom()
    private val serviceLimiter = NearbyRateLimiter(MAX_SERVICES, OBSERVATION_INTERVAL_MS)
    private val noopActionListener = object : WifiP2pManager.ActionListener {
        override fun onSuccess() {}
        override fun onFailure(reason: Int) {}
    }

    private var channel: WifiP2pManager.Channel? = null
    private var channelGeneration: Long = 0L
    private var channelLost: Boolean = false
    private var listenersRegistered: Boolean = false
    private var receiverRegistered: Boolean = false
    // Outstanding removeGroup() requests issued by this app. The wireless slot stays
    // occupied until each result arrives (or the bounded fallback expires).
    private val pendingGroupReleases = LinkedHashSet<Long>()
    private var groupReleaseSequence: Long = 0L

    // Advertising / inbound control arming
    private var localServiceInfo: WifiP2pDnsSdServiceInfo? = null
    private var localServiceInstance: String? = null
    private var localServiceGeneration: Long = 0L
    private var advertiseFailureListener: ((String) -> Unit)? = null
    private var advertisingArmed: Boolean = false
    private var advertiseBaselineReady: Boolean = false
    private var advertiseBaselineExisted: Boolean = false
    private var advertiseBaselineNetworkId: Int? = null
    private var advertiseBaselineNetworkName: String? = null
    private var advertiseBaselineInterface: String? = null

    // Discovery
    private var discoveryActive: Boolean = false
    private var discoveryGeneration: Long = 0L
    private var observationGeneration: Int = 0
    private var serviceRequest: WifiP2pDnsSdServiceRequest? = null
    private var serviceDiscoveryRequested: Boolean = false
    private var discoveryFailureListener: ((String) -> Unit)? = null
    private var lastPeerCount: Int = 0 // capability awareness only; never an observation source
    private val services = LinkedHashMap<DirectServiceKey, DirectServiceRecord>()
    private val handleToService = HashMap<String, DirectServiceRecord>()
    private val observedHandles = LinkedHashSet<String>()

    // Active links (at most one ephemeral group/link at a time) and TCP transports
    private val paths = LinkedHashMap<String, DirectPath>()
    private val tcpTransports = LinkedHashMap<String, DirectTcpTransport>()

    init {
        registerP2pReceiver()
    }

    // ---------------------------------------------------------------------
    // Public API (main thread)
    // ---------------------------------------------------------------------

    fun startAdvertising(descriptor: ByteArray, onFailed: ((String) -> Unit)? = null): Boolean {
        val capability = capabilities.check(NearbyProtocol.KEY_DIRECT)
        if (!capability.available) {
            events.emitError("direct", capability.reason ?: NearbyProtocol.REASON_UNSUPPORTED, "Wi-Fi Direct advertising unavailable")
            return false
        }
        val parsed = NearbyProtocol.parseDescriptor(descriptor)
        if (parsed == null) {
            events.emitError("direct", NearbyProtocol.REASON_PROTOCOL_ERROR, "Invalid Direct descriptor")
            return false
        }
        stopAdvertising()
        advertiseFailureListener = onFailed
        val mgr = manager
        val ch = ensureChannel()
        if (mgr == null || ch == null) {
            advertiseFailureListener = null
            events.emitError("direct", NearbyProtocol.REASON_UNSUPPORTED, "Wi-Fi Direct unavailable")
            return false
        }
        val instance = "yl-" + randomHex(8)
        val txt = mapOf(
            "v" to "1",
            "role" to parsed.roles.toString(),
            "caps" to parsed.capabilities.toString(),
            "rid" to NearbyProtocol.base64UrlNoPadding(parsed.rid),
        )
        val info = try {
            WifiP2pDnsSdServiceInfo.newInstance(instance, NearbyProtocol.BONJOUR_SERVICE_TYPE, txt)
        } catch (_: Throwable) {
            advertiseFailureListener = null
            events.emitError("direct", NearbyProtocol.REASON_PROTOCOL_ERROR, "Invalid Direct service info")
            return false
        }
        localServiceGeneration += 1
        val generation = localServiceGeneration
        localServiceInstance = instance
        localServiceInfo = info
        val listener = object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                // Local service is now discoverable by peers.
            }

            override fun onFailure(reason: Int) {
                mainHandler.post {
                    if (generation != localServiceGeneration) return@post
                    val listener = advertiseFailureListener
                    advertiseFailureListener = null
                    localServiceInfo = null
                    localServiceInstance = null
                    advertisingArmed = false
                    val mapped = mapActionFailure(reason)
                    events.emitError("direct", mapped, "Unable to publish Direct DNS-SD service")
                    events.emitCapabilitiesChanged()
                    listener?.invoke(mapped)
                }
            }
        }
        return try {
            mgr.addLocalService(ch, info, listener)
            armInboundGroupHandling(mgr, ch, generation)
            true
        } catch (t: Throwable) {
            advertiseFailureListener = null
            localServiceInfo = null
            localServiceInstance = null
            advertisingArmed = false
            events.emitError(
                "direct",
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_BUSY,
                "Unable to publish Direct DNS-SD service",
            )
            false
        }
    }

    private fun armInboundGroupHandling(mgr: WifiP2pManager, ch: WifiP2pManager.Channel, generation: Long) {
        advertisingArmed = true
        advertiseBaselineReady = false
        advertiseBaselineExisted = false
        advertiseBaselineNetworkId = null
        advertiseBaselineNetworkName = null
        advertiseBaselineInterface = null
        try {
            mgr.requestGroupInfo(ch, object : WifiP2pManager.GroupInfoListener {
                override fun onGroupInfoAvailable(group: WifiP2pGroup?) {
                    mainHandler.post {
                        if (!advertisingArmed || generation != localServiceGeneration) return@post
                        advertiseBaselineExisted = group != null && !group.networkName.isNullOrBlank()
                        if (advertiseBaselineExisted) {
                            advertiseBaselineNetworkId = group?.networkId
                            advertiseBaselineNetworkName = group?.networkName
                            advertiseBaselineInterface = group?.getInterface()
                        }
                        advertiseBaselineReady = true
                        maybeAttachInboundGroup()
                    }
                }
            })
        } catch (_: Throwable) {
        }
    }

    fun stopAdvertising() {
        localServiceGeneration += 1
        advertiseFailureListener = null
        advertisingArmed = false
        advertiseBaselineReady = false
        advertiseBaselineExisted = false
        advertiseBaselineNetworkId = null
        advertiseBaselineNetworkName = null
        advertiseBaselineInterface = null
        val info = localServiceInfo
        localServiceInfo = null
        localServiceInstance = null
        if (info != null) {
            val mgr = manager
            val ch = channel
            if (mgr != null && ch != null) {
                try {
                    mgr.removeLocalService(ch, info, noopActionListener)
                } catch (_: Throwable) {
                }
            }
        }
    }

    fun startDiscovery(generation: Int = 0, onFailed: ((String) -> Unit)? = null): Boolean {
        val capability = capabilities.check(NearbyProtocol.KEY_DIRECT)
        if (!capability.available) {
            events.emitError("direct", capability.reason ?: NearbyProtocol.REASON_UNSUPPORTED, "Wi-Fi Direct discovery unavailable")
            return false
        }
        stopDiscovery(emitLost = true)
        discoveryFailureListener = onFailed
        observationGeneration = generation
        val mgr = manager
        val ch = ensureChannel()
        if (mgr == null || ch == null) {
            discoveryFailureListener = null
            events.emitError("direct", NearbyProtocol.REASON_UNSUPPORTED, "Wi-Fi Direct unavailable")
            return false
        }
        ensureListeners(mgr, ch)
        discoveryGeneration += 1
        val generation = discoveryGeneration
        discoveryActive = true
        serviceDiscoveryRequested = false
        val request = try {
            WifiP2pDnsSdServiceRequest.newInstance(NearbyProtocol.BONJOUR_SERVICE_TYPE)
        } catch (_: Throwable) {
            discoveryFailureListener = null
            discoveryActive = false
            events.emitError("direct", NearbyProtocol.REASON_UNSUPPORTED, "DNS-SD service request unavailable")
            return false
        }
        serviceRequest = request
        val addListener = object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                mainHandler.post {
                    if (!discoveryActive || generation != discoveryGeneration) return@post
                    discoverServicesNow(mgr, ch, generation)
                }
            }

            override fun onFailure(reason: Int) {
                mainHandler.post {
                    if (generation != discoveryGeneration) return@post
                    val listener = discoveryFailureListener
                    stopDiscovery(emitLost = true)
                    val mapped = mapActionFailure(reason)
                    events.emitError("direct", mapped, "Unable to add Direct service request")
                    events.emitCapabilitiesChanged()
                    listener?.invoke(mapped)
                }
            }
        }
        return try {
            mgr.addServiceRequest(ch, request, addListener)
            true
        } catch (t: Throwable) {
            discoveryFailureListener = null
            discoveryActive = false
            serviceRequest = null
            events.emitError(
                "direct",
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_BUSY,
                "Unable to add Direct service request",
            )
            false
        }
    }

    fun stopDiscovery(emitLost: Boolean) {
        discoveryGeneration += 1
        discoveryFailureListener = null
        discoveryActive = false
        serviceDiscoveryRequested = false
        val generation = observationGeneration
        observationGeneration = 0
        val mgr = manager
        val ch = channel
        val request = serviceRequest
        serviceRequest = null
        if (mgr != null && ch != null) {
            if (request != null) {
                try {
                    mgr.removeServiceRequest(ch, request, noopActionListener)
                } catch (_: Throwable) {
                }
            }
            try {
                mgr.stopPeerDiscovery(ch, noopActionListener)
            } catch (_: Throwable) {
            }
        }
        if (emitLost) {
            for (handle in observedHandles.toList()) {
                events.emitObservationLost(NearbyProtocol.SOURCE_DIRECT, handle, generation)
            }
        }
        observedHandles.clear()
        services.clear()
        handleToService.clear()
        serviceLimiter.reset()
    }

    /**
     * Opens (or adopts) a Direct group for the path [pathHandle]. [serviceHandle] is the
     * direct observation handle on the initiator; the responder side may pass an empty
     * handle and will wait for the system/P2P group that the remote peer forms.
     */
    fun openPath(
        pathHandle: String,
        serviceHandle: String?,
        groupName: String? = null,
        passphrase: String? = null,
        owner: Boolean = false,
    ): Boolean {
        if (pathHandle.isBlank()) return false
        if (findByPathHandle(pathHandle) != null) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_DIRECT, NearbyProtocol.REASON_BUSY)
            return false
        }
        val parsed = if (!serviceHandle.isNullOrBlank()) parseServiceHandle(serviceHandle) else null
        if (!serviceHandle.isNullOrBlank() && parsed == null) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_DIRECT, NearbyProtocol.REASON_PROTOCOL_ERROR)
            return false
        }
        // Adopt an existing control-only / inbound link for the same peer.
        val existing = activeLink()
        if (existing != null) {
            val samePeer = parsed == null || existing.deviceAddress == null ||
                existing.deviceAddress.equals(parsed.first, ignoreCase = true)
            if (groupName == null && existing.pathHandle == null && samePeer) {
                existing.pathHandle = pathHandle
                if (!serviceHandle.isNullOrBlank()) existing.serviceHandle = serviceHandle
                if (existing.stage == 2) emitLinkReady(existing)
                return true
            }
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_DIRECT, NearbyProtocol.REASON_BUSY)
            return false
        }
        val capability = capabilities.check(NearbyProtocol.KEY_DIRECT)
        if (!capability.available) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_DIRECT, capability.reason ?: NearbyProtocol.REASON_UNSUPPORTED)
            return false
        }
        val mgr = manager
        val ch = ensureChannel()
        if (mgr == null || ch == null) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_DIRECT, NearbyProtocol.REASON_UNSUPPORTED)
            return false
        }
        val state = DirectPath(
            linkId = ids.next("direct-link"),
            pathHandle = pathHandle,
            serviceHandle = serviceHandle,
            deviceAddress = parsed?.first,
            instanceName = parsed?.second,
            channel = ch,
            channelGeneration = channelGeneration,
            transportId = ids.next("direct-tcp"),
        )
        paths[state.linkId] = state
        attachTimeout(state)
        if (groupName != null && passphrase != null && Build.VERSION.SDK_INT >= 29) {
            state.transportId = null // Already have a verified control session on GATT.
            state.configuredGroup = groupName
            state.createGroup = owner
            configureGroup(mgr, state, groupName, passphrase)
        } else if (parsed != null) {
            requestBaselineThen(mgr, state, connect = true)
        } else {
            // Responder side without a service handle: wait for the incoming P2P group.
            requestBaselineThen(mgr, state, connect = false)
        }
        return true
    }

    fun hasPath(pathHandle: String): Boolean = findByPathHandle(pathHandle) != null

    fun closePath(pathHandle: String, emitClosed: Boolean): Boolean {
        val state = findByPathHandle(pathHandle) ?: return false
        if (state.closed) return false
        endPath(state, null, emitEvents = emitClosed)
        return true
    }

    /** Releases every group this app created and holds. */
    fun leaveOwnedGroups(): Boolean {
        var released = false
        for (state in paths.values.toList()) {
            if (!state.closed) {
                endPath(state, null)
                released = true
            }
        }
        return released
    }

    fun hasTransport(transportId: String): Boolean = tcpTransports.containsKey(transportId)

    /** True while any Direct group/control link (including an unadopted inbound link) is active. */
    fun hasActivePath(): Boolean = paths.values.any { !it.closed }

    /** True while a removeGroup() request issued by this app has not reported completion. */
    fun isReleasing(): Boolean = pendingGroupReleases.isNotEmpty()

    private fun beginGroupRelease(): Long {
        val id = ++groupReleaseSequence
        pendingGroupReleases.add(id)
        mainHandler.postDelayed({
            pendingGroupReleases.remove(id)
        }, GROUP_RELEASE_TIMEOUT_MS)
        return id
    }

    private fun endGroupRelease(id: Long) {
        pendingGroupReleases.remove(id)
    }

    /** Returns null when the transport is unknown to Direct. */
    fun writeControl(transportId: String, data: ByteArray): Boolean? {
        val transport = tcpTransports[transportId] ?: return null
        if (data.isEmpty()) return true
        if (data.size > MAX_OUTGOING_BYTES || !transport.write(data)) {
            transport.close(NearbyProtocol.REASON_PROTOCOL_ERROR)
            return false
        }
        return true
    }

    fun closeControl(transportId: String): Boolean {
        val transport = tcpTransports[transportId] ?: return false
        transport.close(NearbyProtocol.REASON_CANCELLED)
        return true
    }

    /**
     * Implements connectControl(transport = directTcp).
     *  - With host+port on an already ready group link: opens an additional restricted TCP
     *    stream bound to that group's Network/interface (callback after connect completes).
     *  - Otherwise sourceHandle is a direct service handle: forms (or participates in) the
     *    P2P group and returns a transportId immediately; controlOpened is emitted once the
     *    port 53318 control socket is ready, controlClosed on failure.
     */
    fun connectControlDirect(
        sourceHandle: String?,
        host: String?,
        port: Int?,
        callback: (TransportConnectResult) -> Unit,
    ) {
        val active = activeLink()
        if (!host.isNullOrBlank() && port != null) {
            if (port !in 1..65535) {
                callback(TransportConnectResult(reason = NearbyProtocol.REASON_PROTOCOL_ERROR, detail = "Invalid Direct TCP endpoint"))
                return
            }
            val ready = resolveReadyLink(sourceHandle)
            if (ready != null) {
                openAdditionalTcp(ready, host, port, callback)
                return
            }
        }
        val capability = capabilities.check(NearbyProtocol.KEY_DIRECT)
        if (!capability.available) {
            callback(
                TransportConnectResult(
                    reason = capability.reason ?: NearbyProtocol.REASON_UNSUPPORTED,
                    detail = "Wi-Fi Direct unavailable",
                )
            )
            return
        }
        val parsed = parseServiceHandle(sourceHandle)
        if (parsed == null) {
            callback(TransportConnectResult(reason = NearbyProtocol.REASON_PROTOCOL_ERROR, detail = "Invalid Direct service handle"))
            return
        }
        if (active != null) {
            if (active.transportId == null ||
                (active.deviceAddress != null && !active.deviceAddress.equals(parsed.first, ignoreCase = true))
            ) {
                callback(TransportConnectResult(reason = NearbyProtocol.REASON_BUSY, detail = "Another Direct link is active"))
                return
            }
            callback(TransportConnectResult(transportId = active.transportId))
            return
        }
        if (tcpTransports.size >= MAX_EXTRA_TRANSPORTS) {
            callback(TransportConnectResult(reason = NearbyProtocol.REASON_BUSY, detail = "Too many Direct transports"))
            return
        }
        val mgr = manager
        val ch = ensureChannel()
        if (mgr == null || ch == null) {
            callback(TransportConnectResult(reason = NearbyProtocol.REASON_UNSUPPORTED, detail = "Wi-Fi Direct unavailable"))
            return
        }
        val transportId = ids.next("direct-tcp")
        val state = DirectPath(
            linkId = ids.next("direct-link"),
            pathHandle = null,
            serviceHandle = sourceHandle,
            deviceAddress = parsed.first,
            instanceName = parsed.second,
            channel = ch,
            channelGeneration = channelGeneration,
            transportId = transportId,
        )
        paths[state.linkId] = state
        attachTimeout(state)
        requestBaselineThen(mgr, state, connect = true)
        callback(TransportConnectResult(transportId = transportId))
    }

    fun dispose() {
        advertisingArmed = false
        if (receiverRegistered) {
            receiverRegistered = false
            try {
                appContext.unregisterReceiver(p2pReceiver)
            } catch (_: Throwable) {
            }
        }
        stopDiscovery(emitLost = false)
        stopAdvertising()
        pendingGroupReleases.clear()
        for (state in paths.values.toList()) {
            endPath(state, null, emitEvents = false)
        }
        for (transport in tcpTransports.values.toList()) {
            transport.close(NearbyProtocol.REASON_CANCELLED)
        }
        tcpTransports.clear()
        try {
            ioExecutor.shutdownNow()
        } catch (_: Throwable) {
        }
        listenersRegistered = false
        channel = null
    }

    // ---------------------------------------------------------------------
    // Wi-Fi P2P channel, discovery callbacks
    // ---------------------------------------------------------------------

    private fun ensureChannel(): WifiP2pManager.Channel? {
        val mgr = manager ?: return null
        if (!channelLost) {
            channel?.let { return it }
        }
        channelLost = false
        val newGeneration = channelGeneration + 1
        val listener = object : WifiP2pManager.ChannelListener {
            override fun onChannelDisconnected() {
                mainHandler.post {
                    // A late disconnect callback from a retired channel must never tear
                    // down the freshly created channel/listeners.
                    if (channelGeneration != newGeneration) return@post
                    handleChannelDisconnected()
                }
            }
        }
        val created = try {
            mgr.initialize(appContext, Looper.getMainLooper(), listener)
        } catch (_: Throwable) {
            null
        }
        if (created != null) {
            channel = created
            channelGeneration = newGeneration
            listenersRegistered = false
        }
        return created
    }

    private fun handleChannelDisconnected() {
        // Release request/service state WHILE the old channel reference is still set:
        // removeServiceRequest/stopPeerDiscovery/removeLocalService need it, otherwise
        // the service request and local DNS-SD service leak on the framework side.
        val hadAdvertise = localServiceInfo != null
        val hadDiscovery = discoveryActive
        val advertiseListener = advertiseFailureListener
        val discoveryListener = discoveryFailureListener
        stopDiscovery(emitLost = true)
        stopAdvertising()
        channel = null
        channelLost = true
        channelGeneration += 1
        listenersRegistered = false
        advertisingArmed = false
        for (state in paths.values.toList()) {
            endPath(state, NearbyProtocol.REASON_NETWORK_UNAVAILABLE)
        }
        events.emitError("direct", NearbyProtocol.REASON_DISABLED, "Wi-Fi Direct channel disconnected")
        events.emitCapabilitiesChanged()
        if (hadAdvertise) advertiseListener?.invoke(NearbyProtocol.REASON_NETWORK_UNAVAILABLE)
        if (hadDiscovery) discoveryListener?.invoke(NearbyProtocol.REASON_NETWORK_UNAVAILABLE)
    }

    private fun ensureListeners(mgr: WifiP2pManager, ch: WifiP2pManager.Channel) {
        if (listenersRegistered) return
        try {
            mgr.setDnsSdResponseListeners(ch, dnsSdServiceListener, dnsSdTxtListener)
            listenersRegistered = true
        } catch (_: Throwable) {
        }
    }

    private val dnsSdServiceListener = object : WifiP2pManager.DnsSdServiceResponseListener {
        override fun onDnsSdServiceAvailable(
            instanceName: String?,
            registrationType: String?,
            srcDevice: WifiP2pDevice?,
        ) {
            val name = instanceName?.trim()?.trimEnd('.') ?: return
            val gen = discoveryGeneration
            mainHandler.post {
                if (!discoveryActive || !serviceDiscoveryRequested || gen != discoveryGeneration) return@post
                if (!matchesServiceType(registrationType)) return@post
                val address = srcDevice?.deviceAddress
                if (address.isNullOrBlank() || name.isEmpty()) return@post
                val key = DirectServiceKey(address.uppercase(), name)
                var record = services[key]
                if (record == null) {
                    if (services.size >= MAX_SERVICES) pruneOldestService()
                    record = DirectServiceRecord(key.address, key.instance)
                    services[key] = record
                }
                record.device = srcDevice
                record.registrationType = registrationType
                maybeEmitServiceRecord(record)
            }
        }
    }

    private val dnsSdTxtListener = object : WifiP2pManager.DnsSdTxtRecordListener {
        override fun onDnsSdTxtRecordAvailable(
            domain: String?,
            txtRecord: MutableMap<String, String>?,
            device: WifiP2pDevice?,
        ) {
            val instance = parseInstanceName(domain) ?: return
            val gen = discoveryGeneration
            val copy = txtRecord?.let { LinkedHashMap(it) }
            mainHandler.post {
                if (!discoveryActive || !serviceDiscoveryRequested || gen != discoveryGeneration) return@post
                val address = device?.deviceAddress
                if (address.isNullOrBlank() || instance.isEmpty()) return@post
                val key = DirectServiceKey(address.uppercase(), instance)
                var record = services[key]
                if (record == null) {
                    if (services.size >= MAX_SERVICES) pruneOldestService()
                    record = DirectServiceRecord(key.address, key.instance)
                    services[key] = record
                }
                record.device = device
                record.txt = copy ?: emptyMap()
                maybeEmitServiceRecord(record)
            }
        }
    }

    private fun discoverServicesNow(mgr: WifiP2pManager, ch: WifiP2pManager.Channel, generation: Long) {
        if (!discoveryActive || generation != discoveryGeneration) return
        val serviceActionListener = object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                mainHandler.post {
                    if (generation == discoveryGeneration) serviceDiscoveryRequested = true
                }
            }

            override fun onFailure(reason: Int) {
                mainHandler.post {
                    if (!discoveryActive || generation != discoveryGeneration) return@post
                    val listener = discoveryFailureListener
                    stopDiscovery(emitLost = true)
                    val mapped = mapActionFailure(reason)
                    events.emitError("direct", mapped, "Direct service discovery failed")
                    events.emitCapabilitiesChanged()
                    listener?.invoke(mapped)
                }
            }
        }
        val peerActionListener = object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                // Peer discovery is used only for capability awareness. Peers are never emitted as targets.
                try {
                    mgr.requestPeers(ch, object : WifiP2pManager.PeerListListener {
                        override fun onPeersAvailable(peers: WifiP2pDeviceList?) {
                            mainHandler.post {
                                if (generation == discoveryGeneration) {
                                    lastPeerCount = peers?.deviceList?.size ?: 0
                                }
                            }
                        }
                    })
                } catch (_: Throwable) {
                }
            }

            override fun onFailure(reason: Int) {
                // DNS-SD discovery reports actionable failures; peer discovery failure alone is ignored.
            }
        }
        try {
            mgr.discoverServices(ch, serviceActionListener)
        } catch (_: Throwable) {
        }
        try {
            mgr.discoverPeers(ch, peerActionListener)
        } catch (_: Throwable) {
        }
    }

    private fun pruneOldestService() {
        val victim = services.entries.firstOrNull() ?: return
        services.remove(victim.key)
        val sourceHandle = handleKey(victim.value)
        if (handleToService[sourceHandle] === victim.value) handleToService.remove(sourceHandle)
        if (observedHandles.remove(sourceHandle)) {
            events.emitObservationLost(NearbyProtocol.SOURCE_DIRECT, sourceHandle, observationGeneration)
        }
        serviceLimiter.remove(sourceHandle)
    }

    private fun maybeEmitServiceRecord(record: DirectServiceRecord) {
        val txt = record.txt ?: return
        if (record.registrationType != null && !matchesServiceType(record.registrationType)) return
        val descriptor = parseTxt(txt)
        if (descriptor == null) {
            if (serviceLimiter.allow("invalid|${record.address}|${record.instance}")) {
                events.emitError("direct", NearbyProtocol.REASON_PROTOCOL_ERROR, "Invalid Direct DNS-SD TXT record")
            }
            return
        }
        val sourceHandle = handleKey(record)
        handleToService[sourceHandle] = record
        val now = SystemClock.elapsedRealtime()
        val first = record.lastEmitted == 0L
        if (!first && now - record.lastEmitted < OBSERVATION_INTERVAL_MS) return
        record.lastEmitted = now
        observedHandles.add(sourceHandle)
        events.emitObservation(
            source = NearbyProtocol.SOURCE_DIRECT,
            sourceHandle = sourceHandle,
            descriptor = descriptor,
            generation = observationGeneration,
        )
    }

    private fun handleKey(record: DirectServiceRecord): String =
        "direct|${record.address}|${record.instance}"

    private fun parseTxt(txt: Map<String, String>): ByteArray? {
        if (txt["v"] != "1") return null
        val role = txt["role"]?.toIntOrNull() ?: return null
        if (role !in 1..3) return null
        val caps = txt["caps"]?.toIntOrNull() ?: return null
        if (caps !in 0..0xFFFF) return null
        val ridText = txt["rid"] ?: return null
        if (ridText.length != 22) return null
        val rid = NearbyProtocol.decodeBase64UrlNoPadding(ridText) ?: return null
        if (rid.size != 16) return null
        if (NearbyProtocol.base64UrlNoPadding(rid) != ridText) return null
        val bytes = NearbyProtocol.encodeDescriptor(role, caps, rid)
        return if (NearbyProtocol.parseDescriptor(bytes) != null) bytes else null
    }

    private fun matchesServiceType(registrationType: String?): Boolean {
        if (registrationType.isNullOrBlank()) return true
        return registrationType.contains(NearbyProtocol.BONJOUR_SERVICE_TYPE, ignoreCase = true)
    }

    private fun parseInstanceName(domain: String?): String? {
        val text = domain?.trim()?.trimEnd('.') ?: return null
        val marker = "._yolocal._tcp"
        val index = text.indexOf(marker, ignoreCase = true)
        if (index <= 0) return null
        return text.substring(0, index)
    }

    private fun parseServiceHandle(serviceHandle: String?): Pair<String, String>? {
        if (serviceHandle.isNullOrBlank()) return null
        val parts = serviceHandle.split("|", limit = 3)
        val address: String
        val instance: String
        if (parts.size == 3 && parts[0] == "direct") {
            address = parts[1]
            instance = parts[2]
        } else if (parts.size == 2) {
            address = parts[0]
            instance = parts[1]
        } else {
            return null
        }
        if (!NearbyProtocol.isValidMacAddress(address)) return null
        if (instance.isEmpty() || instance.length > 63) return null
        return address.uppercase() to instance
    }

    // ---------------------------------------------------------------------
    // Group negotiation and restricted control socket
    // ---------------------------------------------------------------------

    private fun attachTimeout(state: DirectPath) {
        val timeout = Runnable {
            if (!state.closed && state.stage < 2) {
                endPath(state, NearbyProtocol.REASON_TIMEOUT)
            }
        }
        state.timeout = timeout
        mainHandler.postDelayed(timeout, PATH_TIMEOUT_MS)
    }

    private fun captureBaseline(state: DirectPath, group: WifiP2pGroup?) {
        state.baselineExisted = group != null && !group.networkName.isNullOrBlank()
        state.baselineNetworkId = if (state.baselineExisted) group?.networkId else null
        state.baselineNetworkName = if (state.baselineExisted) group?.networkName else null
        state.baselineInterface = if (state.baselineExisted) group?.getInterface() else null
    }

    private fun requestBaselineThen(mgr: WifiP2pManager, state: DirectPath, connect: Boolean) {
        try {
            mgr.requestGroupInfo(state.channel, object : WifiP2pManager.GroupInfoListener {
                override fun onGroupInfoAvailable(group: WifiP2pGroup?) {
                    mainHandler.post {
                        if (!isActive(state)) return@post
                        if (state.stage != 0) return@post
                        if (connect) {
                            if (state.connectRequested) return@post
                            captureBaseline(state, group)
                            connectToService(mgr, state)
                        } else if (state.poll == null) {
                            captureBaseline(state, group)
                            scheduleGroupPoll(mgr, state)
                        }
                    }
                }
            })
        } catch (t: Throwable) {
            endPath(
                state,
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_BUSY,
            )
        }
    }

    @android.annotation.TargetApi(29)
    private fun configureGroup(mgr: WifiP2pManager, state: DirectPath, name: String, key: String) {
        try {
            mgr.requestGroupInfo(state.channel) { before ->
                if (!isActive(state)) return@requestGroupInfo
                if (before != null) {
                    endPath(state, NearbyProtocol.REASON_BUSY)
                    return@requestGroupInfo
                }
                val listener = object : WifiP2pManager.ActionListener {
                    override fun onSuccess() {
                        if (!isActive(state)) return
                        state.connectAccepted = true
                        scheduleGroupPoll(mgr, state)
                    }

                    override fun onFailure(reason: Int) {
                        if (isActive(state)) endPath(state, mapActionFailure(reason))
                    }
                }
                try {
                    val config = WifiP2pConfig.Builder()
                        .setNetworkName(name)
                        .setPassphrase(key)
                        .enablePersistentMode(false)
                        .build()
                    state.connectRequested = true
                    if (state.createGroup) mgr.createGroup(state.channel, config, listener)
                    else mgr.connect(state.channel, config, listener)
                } catch (e: Exception) {
                    endPath(state, if (e is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_LINK_FAILED)
                }
            }
        } catch (e: Exception) {
            endPath(state, if (e is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_LINK_FAILED)
        }
    }

    private fun connectToService(mgr: WifiP2pManager, state: DirectPath) {
        if (!isActive(state) || state.connectRequested) return
        val address = state.deviceAddress
        if (address.isNullOrBlank()) {
            endPath(state, NearbyProtocol.REASON_PROTOCOL_ERROR)
            return
        }
        state.connectRequested = true
        val config = WifiP2pConfig()
        config.deviceAddress = address
        config.wps.setup = WpsInfo.PBC
        val listener = object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                mainHandler.post {
                    if (!isActive(state) || state.stage != 0) return@post
                    state.connectAccepted = true
                    scheduleGroupPoll(mgr, state)
                }
            }

            override fun onFailure(reason: Int) {
                mainHandler.post {
                    if (!isActive(state)) return@post
                    if (reason == WifiP2pManager.BUSY && !state.baselineExisted && state.stage == 0) {
                        // A concurrent inbound/outbound negotiation may already be forming the group.
                        // Only wait for it when no pre-existing (user) group was present.
                        scheduleGroupPoll(mgr, state)
                    } else {
                        endPath(state, mapActionFailure(reason))
                    }
                }
            }
        }
        try {
            mgr.connect(state.channel, config, listener)
        } catch (t: Throwable) {
            endPath(
                state,
                when (t) {
                    is SecurityException -> NearbyProtocol.REASON_PERMISSION_DENIED
                    is IllegalArgumentException -> NearbyProtocol.REASON_PROTOCOL_ERROR
                    else -> NearbyProtocol.REASON_LINK_FAILED
                },
            )
        }
    }

    private fun scheduleGroupPoll(mgr: WifiP2pManager, state: DirectPath) {
        if (state.poll != null) return
        val poll = object : Runnable {
            override fun run() {
                if (!isActive(state) || state.stage != 0) return
                try {
                    mgr.requestConnectionInfo(state.channel, object : WifiP2pManager.ConnectionInfoListener {
                        override fun onConnectionInfoAvailable(info: WifiP2pInfo?) {
                            mainHandler.post {
                                if (!isActive(state) || state.stage != 0) return@post
                                if (info != null && info.groupFormed && info.groupOwnerAddress != null) {
                                    onGroupFormed(mgr, state, info)
                                }
                            }
                        }
                    })
                } catch (_: Throwable) {
                }
                mainHandler.postDelayed(this, POLL_INTERVAL_MS)
            }
        }
        state.poll = poll
        mainHandler.postDelayed(poll, 300L)
    }

    private fun onGroupFormed(mgr: WifiP2pManager, state: DirectPath, info: WifiP2pInfo) {
        if (!isActive(state) || state.stage != 0) return
        state.stage = 1
        state.isGroupOwner = info.isGroupOwner
        state.groupOwnerAddress = info.groupOwnerAddress
        state.createdByUs = state.configuredGroup == null && !state.baselineExisted
        val listener = object : WifiP2pManager.GroupInfoListener {
            override fun onGroupInfoAvailable(group: WifiP2pGroup?) {
                mainHandler.post {
                    if (!isActive(state)) return@post
                    completeGroupFormation(mgr, state, info, group)
                }
            }
        }
        try {
            mgr.requestGroupInfo(state.channel, listener)
        } catch (_: Throwable) {
            endPath(state, NearbyProtocol.REASON_PROTOCOL_ERROR)
        }
    }

    private fun completeGroupFormation(
        mgr: WifiP2pManager,
        state: DirectPath,
        info: WifiP2pInfo,
        group: WifiP2pGroup?,
    ) {
        if (group == null) {
            endPath(state, NearbyProtocol.REASON_PROTOCOL_ERROR)
            return
        }
        val interfaceName = group.getInterface()
        if (interfaceName.isNullOrBlank()) {
            endPath(state, NearbyProtocol.REASON_PROTOCOL_ERROR)
            return
        }
        if (group.isGroupOwner != info.isGroupOwner) {
            endPath(state, NearbyProtocol.REASON_PROTOCOL_ERROR)
            return
        }
        val groupName = group.networkName
        if (state.configuredGroup != null && (groupName != state.configuredGroup || state.createGroup != info.isGroupOwner)) {
            // An unrelated foreground application may have formed a group first.
            state.createdByUs = false
            endPath(state, NearbyProtocol.REASON_BUSY)
            return
        }
        val sameNetworkId = state.baselineNetworkId != null &&
            state.baselineNetworkId == group.networkId &&
            state.baselineNetworkId != WifiP2pGroup.NETWORK_ID_TEMPORARY
        val sameName = state.baselineNetworkName != null && groupName == state.baselineNetworkName
        val sameInterfaceOnly = state.baselineInterface != null && interfaceName == state.baselineInterface &&
            state.baselineNetworkName == null
        val sameAsBaseline = state.baselineExisted && (sameNetworkId || sameName || sameInterfaceOnly)
        if (sameAsBaseline) {
            // Never adopt or tear down a group that pre-dated our connect/arm request. For the
            // responder wait path keep polling until a genuinely new inbound group appears.
            if (!state.connectRequested && !state.createdByUs) {
                state.stage = 0
                state.isGroupOwner = info.isGroupOwner
                state.groupOwnerAddress = info.groupOwnerAddress
                state.poll?.let { mainHandler.removeCallbacks(it) }
                state.poll = null
                scheduleGroupPoll(mgr, state)
                return
            }
            endPath(state, NearbyProtocol.REASON_BUSY)
            return
        }
        state.createdByUs = !sameAsBaseline
        state.groupNetworkName = groupName
        state.interfaceName = interfaceName
        state.isGroupOwner = info.isGroupOwner
        state.groupOwnerAddress = info.groupOwnerAddress

        if (!info.isGroupOwner) {
            val ownerAddress = group.owner?.deviceAddress
            if (!state.deviceAddress.isNullOrBlank() && !ownerAddress.isNullOrBlank() &&
                !ownerAddress.equals(state.deviceAddress, ignoreCase = true)
            ) {
                // The system joined a group owned by a different device than the selected service.
                endPath(state, NearbyProtocol.REASON_PROTOCOL_ERROR)
                return
            }
            if (state.deviceAddress.isNullOrBlank() && !ownerAddress.isNullOrBlank()) {
                state.deviceAddress = ownerAddress.uppercase()
            }
        }

        val network = NearbyNet.findNetworkByInterface(connectivityManager, interfaceName)
        val linkProperties = try {
            network?.let { connectivityManager?.getLinkProperties(it) }
        } catch (_: Throwable) {
            null
        }
        state.networkRef = NearbyNet.networkRef(network)
        val localAddress = NearbyNet.pickIpv4(linkProperties) ?: localIpv4ForInterface(interfaceName)
        if (state.configuredGroup != null) {
            // Group formation and DHCP completion are separate callbacks on some devices.
            if (localAddress == null) {
                state.stage = 0
                state.poll?.let { mainHandler.removeCallbacks(it) }
                state.poll = null
                scheduleGroupPoll(mgr, state)
                return
            }
            state.localAddress = localAddress
            state.stage = 2
            state.timeout?.let { mainHandler.removeCallbacks(it) }
            state.poll?.let { mainHandler.removeCallbacks(it) }
            emitLinkReady(state)
            startHealthChecks(state)
            return
        }
        if (localAddress == null) {
            endPath(state, NearbyProtocol.REASON_PROTOCOL_ERROR)
            return
        }
        state.localAddress = localAddress

        if (info.isGroupOwner) {
            startGroupOwnerServer(state, localAddress)
        } else {
            val groupOwner = info.groupOwnerAddress
            if (groupOwner == null) {
                endPath(state, NearbyProtocol.REASON_PROTOCOL_ERROR)
                return
            }
            connectClientControl(state, groupOwner)
        }
    }

    private fun localIpv4ForInterface(interfaceName: String): String? {
        return try {
            val iface = NetworkInterface.getByName(interfaceName) ?: return null
            val candidates = iface.interfaceAddresses.map { it.address }
                .filterIsInstance<Inet4Address>()
                .filter { !it.isLoopbackAddress && !it.isLinkLocalAddress && !it.isAnyLocalAddress }
            (candidates.firstOrNull { it.isSiteLocalAddress } ?: candidates.firstOrNull())?.hostAddress
        } catch (_: Throwable) {
            null
        }
    }

    private fun startGroupOwnerServer(state: DirectPath, localAddress: String) {
        val serverSocket = try {
            val socket = ServerSocket()
            socket.reuseAddress = false
            socket.bind(InetSocketAddress(InetAddress.getByName(localAddress), NearbyProtocol.DIRECT_CONTROL_PORT))
            socket
        } catch (_: BindException) {
            endPath(state, NearbyProtocol.REASON_BUSY)
            return
        } catch (_: Throwable) {
            endPath(state, NearbyProtocol.REASON_LINK_FAILED)
            return
        }
        state.serverSocket = serverSocket
        ioExecutor.execute {
            try {
                val socket = serverSocket.accept()
                mainHandler.post {
                    if (!isActive(state) || state.stage >= 2) {
                        try {
                            socket.close()
                        } catch (_: Throwable) {
                        }
                        return@post
                    }
                    try {
                        serverSocket.close()
                    } catch (_: Throwable) {
                    }
                    state.serverSocket = null
                    state.pendingSocket = socket
                    // ServerSocket.accept(): the remote peer called connect(), so this side is the TLS server.
                    onControlSocketReady(state, socket, tlsClient = false)
                }
            } catch (_: Throwable) {
                mainHandler.post {
                    if (isActive(state) && state.stage < 2) {
                        endPath(state, NearbyProtocol.REASON_LINK_FAILED)
                    }
                }
            }
        }
    }

    private fun connectClientControl(state: DirectPath, groupOwner: InetAddress) {
        val interfaceName = state.interfaceName
        val localAddress = state.localAddress
        ioExecutor.execute {
            val socket = Socket()
            var error: String? = null
            try {
                socket.tcpNoDelay = true
                val network = NearbyNet.findNetworkByInterface(connectivityManager, interfaceName)
                if (network != null) {
                    try {
                        network.bindSocket(socket)
                    } catch (_: Throwable) {
                    }
                } else {
                    localAddress?.let { local ->
                        try {
                            socket.bind(InetSocketAddress(InetAddress.getByName(local), 0))
                        } catch (_: Throwable) {
                        }
                    }
                }
                socket.connect(
                    InetSocketAddress(groupOwner, NearbyProtocol.DIRECT_CONTROL_PORT),
                    TCP_CONNECT_TIMEOUT_MS,
                )
            } catch (_: SocketTimeoutException) {
                error = NearbyProtocol.REASON_TIMEOUT
            } catch (_: SecurityException) {
                error = NearbyProtocol.REASON_PERMISSION_DENIED
            } catch (_: Throwable) {
                error = NearbyProtocol.REASON_LINK_FAILED
            }
            mainHandler.post {
                if (error != null || !isActive(state) || state.stage >= 2) {
                    try {
                        socket.close()
                    } catch (_: Throwable) {
                    }
                    if (error != null && isActive(state)) endPath(state, error)
                    return@post
                }
                state.pendingSocket = socket
                // This device called socket.connect() to the group owner, so it is the TLS client.
                onControlSocketReady(state, socket, tlsClient = true)
            }
        }
    }

    private fun onControlSocketReady(state: DirectPath, socket: Socket, tlsClient: Boolean) {
        if (!isActive(state) || state.stage >= 2) return
        state.stage = 2
        state.timeout?.let { mainHandler.removeCallbacks(it) }
        state.timeout = null
        state.poll?.let { mainHandler.removeCallbacks(it) }
        state.poll = null
        val transportId = state.transportId ?: ids.next("direct-tcp").also { state.transportId = it }
        val transport = DirectTcpTransport(transportId, socket, state.linkId) { reason ->
            handleTransportClosed(transportId, reason)
        }
        tcpTransports[transportId] = transport
        state.transportCreated = true
        state.peerHost = NearbyNet.formatPeerHost(socket.inetAddress, state.interfaceName, socket.localAddress)
        state.socketLocalAddress = NearbyNet.formatLocalHost(socket.localAddress, state.interfaceName) ?: state.localAddress
        events.emitControlOpened(transportId, tlsClient)
        transport.start()
        emitLinkReady(state)
        startHealthChecks(state)
    }

    private fun emitLinkReady(state: DirectPath) {
        if (state.linkReadyEmitted) return
        val pathHandle = state.pathHandle ?: return
        state.linkReadyEmitted = true
        events.emitLinkReady(
            pathHandle = pathHandle,
            kind = NearbyProtocol.KIND_DIRECT,
            host = state.peerHost,
            port = NearbyProtocol.DIRECT_CONTROL_PORT,
            localAddress = state.socketLocalAddress ?: state.localAddress,
            interfaceName = state.interfaceName,
            networkRef = state.networkRef,
        )
    }

    private fun handleTransportClosed(transportId: String, reason: String) {
        val state = paths.values.firstOrNull { !it.closed && (it.transportId == transportId || it.extraTransportIds.contains(transportId)) }
        if (state == null) {
            // Additional TCP transport: nothing else to release here.
            return
        }
        if (state.extraTransportIds.remove(transportId)) return
        if (state.transportId == transportId && state.pathHandle == null) {
            // An auto inbound control-only link that was never adopted: release the group now.
            endPath(state, reason, emitEvents = false)
        }
    }

    private fun startHealthChecks(state: DirectPath) {
        val mgr = manager ?: return
        val check = object : Runnable {
            override fun run() {
                if (!isActive(state)) return
                try {
                    mgr.requestConnectionInfo(state.channel, object : WifiP2pManager.ConnectionInfoListener {
                        override fun onConnectionInfoAvailable(info: WifiP2pInfo?) {
                            mainHandler.post {
                                if (!isActive(state)) return@post
                                handlePathProbeResult(state, info, "healthCheck")
                            }
                        }
                    })
                } catch (_: Throwable) {
                }
                mainHandler.postDelayed(this, HEALTH_INTERVAL_MS)
            }
        }
        state.health = check
        mainHandler.postDelayed(check, HEALTH_INTERVAL_MS)
    }

    private fun openAdditionalTcp(
        path: DirectPath,
        host: String,
        port: Int,
        callback: (TransportConnectResult) -> Unit,
    ) {
        if (tcpTransports.size >= MAX_EXTRA_TRANSPORTS) {
            callback(TransportConnectResult(reason = NearbyProtocol.REASON_BUSY, detail = "Too many Direct transports"))
            return
        }
        val transportId = ids.next("direct-tcp")
        val pathInterface = path.interfaceName
        val pathLocalAddress = path.localAddress
        ioExecutor.execute {
            val socket = Socket()
            var error: String? = null
            try {
                socket.tcpNoDelay = true
                val network = NearbyNet.findNetworkByInterface(connectivityManager, pathInterface)
                if (network != null) {
                    try {
                        network.bindSocket(socket)
                    } catch (_: Throwable) {
                    }
                } else {
                    pathLocalAddress?.let { local ->
                        try {
                            socket.bind(InetSocketAddress(InetAddress.getByName(local), 0))
                        } catch (_: Throwable) {
                        }
                    }
                }
                socket.connect(InetSocketAddress(host, port), TCP_CONNECT_TIMEOUT_MS)
            } catch (_: SocketTimeoutException) {
                error = NearbyProtocol.REASON_TIMEOUT
            } catch (_: SecurityException) {
                error = NearbyProtocol.REASON_PERMISSION_DENIED
            } catch (_: Throwable) {
                error = NearbyProtocol.REASON_LINK_FAILED
            }
            mainHandler.post {
                if (error != null || !isActive(path)) {
                    try {
                        socket.close()
                    } catch (_: Throwable) {
                    }
                    callback(
                        TransportConnectResult(
                            reason = error ?: NearbyProtocol.REASON_NETWORK_UNAVAILABLE,
                            detail = "Direct TCP connect failed",
                        )
                    )
                    return@post
                }
                if (tcpTransports.size >= MAX_EXTRA_TRANSPORTS) {
                    try {
                        socket.close()
                    } catch (_: Throwable) {
                    }
                    callback(TransportConnectResult(reason = NearbyProtocol.REASON_BUSY, detail = "Too many Direct transports"))
                    return@post
                }
                path.extraTransportIds.add(transportId)
                val transport = DirectTcpTransport(transportId, socket, path.linkId) { reason ->
                    handleTransportClosed(transportId, reason)
                }
                tcpTransports[transportId] = transport
                callback(TransportConnectResult(transportId = transportId))
                // openAdditionalTcp only connects out to host:port, so this side is the TLS client.
                events.emitControlOpened(transportId, tlsClient = true)
                transport.start()
            }
        }
    }

    private fun resolveReadyLink(sourceHandle: String?): DirectPath? {
        val ready = paths.values.filter { isActive(it) && it.stage == 2 }
        if (ready.isEmpty()) return null
        if (!sourceHandle.isNullOrBlank()) {
            val parsed = parseServiceHandle(sourceHandle)
            return ready.firstOrNull {
                it.serviceHandle == sourceHandle || it.pathHandle == sourceHandle || it.transportId == sourceHandle ||
                    (parsed != null && it.deviceAddress.equals(parsed.first, ignoreCase = true))
            }
        }
        return if (ready.size == 1) ready[0] else null
    }

    private fun activeLink(): DirectPath? = paths.values.firstOrNull { !it.closed }

    private fun findByPathHandle(pathHandle: String): DirectPath? =
        paths.values.firstOrNull { !it.closed && it.pathHandle == pathHandle }

    private fun isActive(state: DirectPath): Boolean =
        !state.closed && paths[state.linkId] === state

    private fun endPath(state: DirectPath, failureReason: String?, emitEvents: Boolean = true) {
        if (state.closed) return
        state.closed = true
        paths.remove(state.linkId)
        state.timeout?.let { mainHandler.removeCallbacks(it) }
        state.timeout = null
        state.poll?.let { mainHandler.removeCallbacks(it) }
        state.poll = null
        state.health?.let { mainHandler.removeCallbacks(it) }
        state.health = null
        val serverSocket = state.serverSocket
        state.serverSocket = null
        if (serverSocket != null) {
            try {
                serverSocket.close()
            } catch (_: Throwable) {
            }
        }
        val pending = state.pendingSocket
        state.pendingSocket = null
        if (pending != null) {
            try {
                pending.close()
            } catch (_: Throwable) {
            }
        }
        val closeReason = failureReason ?: NearbyProtocol.REASON_CANCELLED
        val transportId = state.transportId
        if (state.transportCreated && transportId != null) {
            tcpTransports[transportId]?.close(closeReason)
        } else if (transportId != null) {
            events.emitControlClosed(transportId, closeReason)
        }
        for (extraId in state.extraTransportIds.toList()) {
            tcpTransports[extraId]?.close(closeReason)
        }
        state.extraTransportIds.clear()

        if (state.stage < 2 && state.connectRequested && !state.createdByUs && !state.baselineExisted) {
            try {
                manager?.cancelConnect(state.channel, noopActionListener)
            } catch (_: Throwable) {
            }
        }
        if (state.createdByUs) {
            // Only a group/connection this app created (none existed before our connect/arm) is torn down.
            val mgr = manager
            if (mgr != null) {
                val releaseId = beginGroupRelease()
                try {
                    mgr.removeGroup(state.channel, object : WifiP2pManager.ActionListener {
                        override fun onSuccess() {
                            mainHandler.post { endGroupRelease(releaseId) }
                        }

                        override fun onFailure(reason: Int) {
                            mainHandler.post { endGroupRelease(releaseId) }
                        }
                    })
                } catch (_: Throwable) {
                    endGroupRelease(releaseId)
                }
            }
        }
        val pathHandle = state.pathHandle
        if (emitEvents && pathHandle != null) {
            if (failureReason != null) {
                events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_DIRECT, failureReason)
            } else {
                events.emitPathClosed(pathHandle)
            }
        }
    }

    // ---------------------------------------------------------------------
    // Incoming group while advertising (Direct-only control handshake)
    // ---------------------------------------------------------------------

    private fun maybeAttachInboundGroup() {
        if (!advertisingArmed || !advertiseBaselineReady || activeLink() != null) return
        val mgr = manager ?: return
        val ch = channel ?: return
        try {
            mgr.requestConnectionInfo(ch, object : WifiP2pManager.ConnectionInfoListener {
                override fun onConnectionInfoAvailable(info: WifiP2pInfo?) {
                    mainHandler.post {
                        if (!advertisingArmed || activeLink() != null) return@post
                        if (info == null || !info.groupFormed || info.groupOwnerAddress == null) return@post
                        val gen = localServiceGeneration
                        try {
                            mgr.requestGroupInfo(ch, object : WifiP2pManager.GroupInfoListener {
                                override fun onGroupInfoAvailable(group: WifiP2pGroup?) {
                                    mainHandler.post {
                                        if (!advertisingArmed || gen != localServiceGeneration ||
                                            activeLink() != null || group == null
                                        ) {
                                            return@post
                                        }
                                        val iface = group.getInterface()
                                        if (iface.isNullOrBlank()) return@post
                                        val sameNetworkId = advertiseBaselineNetworkId != null &&
                                            advertiseBaselineNetworkId == group.networkId &&
                                            advertiseBaselineNetworkId != WifiP2pGroup.NETWORK_ID_TEMPORARY
                                        val sameName = advertiseBaselineNetworkName != null &&
                                            group.networkName == advertiseBaselineNetworkName
                                        val sameBaseline = advertiseBaselineExisted && (sameNetworkId || sameName)
                                        if (sameBaseline) {
                                            // A pre-existing group that belongs to someone else: never touch it.
                                            return@post
                                        }
                                        val ownerAddress = if (!info.isGroupOwner) group.owner?.deviceAddress else null
                                        val state = DirectPath(
                                            linkId = ids.next("direct-link"),
                                            pathHandle = null,
                                            serviceHandle = null,
                                            deviceAddress = ownerAddress?.uppercase(),
                                            instanceName = null,
                                            channel = ch,
                                            channelGeneration = channelGeneration,
                                            transportId = ids.next("direct-tcp"),
                                        )
                                        state.baselineExisted = advertiseBaselineExisted
                                        state.baselineNetworkId = advertiseBaselineNetworkId
                                        state.baselineNetworkName = advertiseBaselineNetworkName
                                        state.baselineInterface = advertiseBaselineInterface
                                        state.stage = 1
                                        state.isGroupOwner = info.isGroupOwner
                                        state.groupOwnerAddress = info.groupOwnerAddress
                                        state.createdByUs = !sameBaseline
                                        paths[state.linkId] = state
                                        attachTimeout(state)
                                        completeGroupFormation(mgr, state, info, group)
                                    }
                                }
                            })
                        } catch (_: Throwable) {
                        }
                    }
                }
            })
        } catch (_: Throwable) {
        }
    }

    // ---------------------------------------------------------------------
    // Capability broadcasts
    // ---------------------------------------------------------------------

    private fun registerP2pReceiver() {
        try {
            val filter = IntentFilter().apply {
                addAction(WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION)
                addAction(WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION)
            }
            if (Build.VERSION.SDK_INT >= 33) {
                appContext.registerReceiver(p2pReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                appContext.registerReceiver(p2pReceiver, filter)
            }
            receiverRegistered = true
        } catch (_: Throwable) {
            receiverRegistered = false
        }
    }

    private val p2pReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION -> {
                    val state = intent.getIntExtra(WifiP2pManager.EXTRA_WIFI_STATE, -1)
                    if (state != WifiP2pManager.WIFI_P2P_STATE_ENABLED) {
                        mainHandler.post { handleP2pDisabled() }
                    } else {
                        mainHandler.post { maybeAttachInboundGroup() }
                    }
                }
                WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION -> {
                    mainHandler.post {
                        maybeAttachInboundGroup()
                        verifyActivePaths()
                    }
                }
            }
        }
    }

    private fun handleP2pDisabled() {
        val hadAdvertise = localServiceInfo != null
        val hadDiscovery = discoveryActive
        val advertiseListener = advertiseFailureListener
        val discoveryListener = discoveryFailureListener
        stopDiscovery(emitLost = true)
        stopAdvertising()
        for (state in paths.values.toList()) {
            endPath(state, NearbyProtocol.REASON_DISABLED)
        }
        events.emitError("direct", NearbyProtocol.REASON_DISABLED, "Wi-Fi Direct disabled")
        events.emitCapabilitiesChanged()
        if (hadAdvertise) advertiseListener?.invoke(NearbyProtocol.REASON_DISABLED)
        if (hadDiscovery) discoveryListener?.invoke(NearbyProtocol.REASON_DISABLED)
    }

    private fun verifyActivePaths() {
        val mgr = manager ?: return
        for (state in paths.values.toList()) {
            if (!isActive(state) || state.stage < 1) continue
            try {
                mgr.requestConnectionInfo(state.channel, object : WifiP2pManager.ConnectionInfoListener {
                    override fun onConnectionInfoAvailable(info: WifiP2pInfo?) {
                        mainHandler.post {
                            if (!isActive(state)) return@post
                            handlePathProbeResult(state, info, "connectionBroadcast")
                        }
                    }
                })
            } catch (_: Throwable) {
            }
        }
    }

    private fun handlePathProbeResult(state: DirectPath, info: WifiP2pInfo?, source: String) {
        if (isPathLost(state, info)) {
            state.healthMisses += 1
            Log.d(
                TAG,
                "$source negative (${state.healthMisses}/$HEALTH_FAILURE_THRESHOLD) path=${state.pathHandle} " +
                    "info=${describeConnectionInfo(info)}",
            )
            if (state.healthMisses >= HEALTH_FAILURE_THRESHOLD) {
                endPath(state, NearbyProtocol.REASON_NETWORK_UNAVAILABLE)
            }
        } else {
            state.healthMisses = 0
        }
    }

    private fun isPathLost(state: DirectPath, info: WifiP2pInfo?): Boolean {
        if (info == null || !info.groupFormed) return true
        if (info.isGroupOwner != state.isGroupOwner) return true
        val expected = state.groupOwnerAddress?.hostAddress
        val actual = info.groupOwnerAddress?.hostAddress
        if (expected != null && actual != null && expected != actual) return true
        return false
    }

    private fun describeConnectionInfo(info: WifiP2pInfo?): String {
        if (info == null) return "null"
        return "formed=${info.groupFormed},isGo=${info.isGroupOwner},ownerAddr=${info.groupOwnerAddress?.hostAddress}"
    }

    // ---------------------------------------------------------------------
    // Restricted TCP transport
    // ---------------------------------------------------------------------

    private inner class DirectTcpTransport(
        val transportId: String,
        private val socket: Socket,
        val linkId: String?,
        private val onClosed: ((String) -> Unit)? = null,
    ) {
        private val closed = AtomicBoolean(false)
        private val lock = Object()
        private val queue = ArrayDeque<ByteArray>()
        private var queuedBytes = 0
        private var inboundBytes = 0

        fun start() {
            Thread({ readLoop() }, "yolocal-direct-r-$transportId").apply {
                isDaemon = true
                start()
            }
            Thread({ writeLoop() }, "yolocal-direct-w-$transportId").apply {
                isDaemon = true
                start()
            }
        }

        fun write(data: ByteArray): Boolean {
            if (closed.get()) return false
            synchronized(lock) {
                if (closed.get()) return false
                if (queuedBytes + data.size > MAX_OUTGOING_BYTES) return false
                queue.addLast(data.copyOf())
                queuedBytes += data.size
                lock.notifyAll()
            }
            return true
        }

        fun close(reason: String) {
            if (!closed.compareAndSet(false, true)) return
            synchronized(lock) {
                queue.clear()
                queuedBytes = 0
                inboundBytes = 0
                lock.notifyAll()
            }
            try {
                socket.close()
            } catch (_: Throwable) {
            }
            mainHandler.post {
                if (tcpTransports[transportId] === this) tcpTransports.remove(transportId)
                events.emitControlClosed(transportId, reason)
                onClosed?.invoke(reason)
            }
        }

        private fun readLoop() {
            val buffer = ByteArray(16 * 1024)
            try {
                val input = socket.getInputStream()
                while (!closed.get()) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    if (read > 0) {
                        val chunk = buffer.copyOf(read)
                        synchronized(lock) { inboundBytes += read }
                        events.emitControlBytes(transportId, chunk)
                        // The dispatcher runs on the main looper in FIFO order: this drain
                        // marker runs after the controlBytes delivery above.
                        mainHandler.post {
                            synchronized(lock) {
                                inboundBytes = maxOf(0, inboundBytes - chunk.size)
                                lock.notifyAll()
                            }
                        }
                        // Backpressure: while the main-thread event queue is saturated, stop
                        // reading so TCP flow control pushes back on the peer instead of
                        // buffering unbounded bytes in the JVM/heap.
                        synchronized(lock) {
                            while (inboundBytes > MAX_INCOMING_BYTES && !closed.get()) {
                                try {
                                    lock.wait()
                                } catch (_: InterruptedException) {
                                    close(NearbyProtocol.REASON_CANCELLED)
                                    return
                                }
                            }
                        }
                    }
                }
                close("disconnected")
            } catch (_: Throwable) {
                close(if (closed.get()) NearbyProtocol.REASON_CANCELLED else "disconnected")
            }
        }

        private fun writeLoop() {
            try {
                val output = socket.getOutputStream()
                while (true) {
                    val chunk: ByteArray
                    synchronized(lock) {
                        while (queue.isEmpty() && !closed.get()) {
                            try {
                                lock.wait()
                            } catch (_: InterruptedException) {
                                close(NearbyProtocol.REASON_CANCELLED)
                                return
                            }
                        }
                        if (closed.get() && queue.isEmpty()) return
                        if (queue.isEmpty()) continue
                        chunk = queue.removeFirst()
                        queuedBytes -= chunk.size
                    }
                    output.write(chunk)
                    output.flush()
                }
            } catch (_: Throwable) {
                close(if (closed.get()) NearbyProtocol.REASON_CANCELLED else "disconnected")
            }
        }
    }

    private fun mapActionFailure(reason: Int): String = when (reason) {
        WifiP2pManager.P2P_UNSUPPORTED -> NearbyProtocol.REASON_UNSUPPORTED
        WifiP2pManager.BUSY, WifiP2pManager.NO_SERVICE_REQUESTS -> NearbyProtocol.REASON_BUSY
        else -> NearbyProtocol.REASON_LINK_FAILED
    }

    private fun randomHex(bytes: Int): String {
        val data = ByteArray(bytes)
        random.nextBytes(data)
        return data.joinToString("") { "%02x".format(it.toInt() and 0xFF) }
    }
}
