package org.localsend.localsend_app.nearby

import android.annotation.SuppressLint
import android.annotation.TargetApi
import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.aware.AttachCallback
import android.net.wifi.aware.DiscoverySession
import android.net.wifi.aware.DiscoverySessionCallback
import android.net.wifi.aware.PeerHandle
import android.net.wifi.aware.PublishConfig
import android.net.wifi.aware.PublishDiscoverySession
import android.net.wifi.aware.SubscribeConfig
import android.net.wifi.aware.SubscribeDiscoverySession
import android.net.wifi.aware.WifiAwareManager
import android.net.wifi.aware.WifiAwareNetworkInfo
import android.net.wifi.aware.WifiAwareNetworkSpecifier
import android.net.wifi.aware.WifiAwareSession
import android.os.Build
import android.os.Handler
import android.os.SystemClock
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.atomic.AtomicInteger

/**
 * Wi-Fi Aware adapter:
 *  - publish/subscribe service "yolocal-nearby" with the 20 byte descriptor as service specific info;
 *  - bounded discovery-message control transport (`awareMessage`) that relays bytes as
 *    controlBytes/controlClosed events (the datagram framing lives in Rust);
 *  - secure data path (`openAwarePath`) via WifiAwareNetworkSpecifier with passphrase + port;
 *    linkReady is emitted only after Network, LinkProperties and WifiAwareNetworkInfo are all present.
 *
 * API 26 is required for discovery; API 29 is required for the data path and
 * NetworkInfo. Older devices report `unsupported` and never publish data-path capabilities.
 */
@SuppressLint("MissingPermission")
class NearbyAware(
    context: Context,
    private val mainHandler: Handler,
    private val events: NearbyEventDispatcher,
    private val capabilities: NearbyCapabilities,
    private val ids: NearbyIds,
) {
    companion object {
        private const val KIND_PUBLISH = 0
        private const val KIND_SUBSCRIBE = 1
        private const val MAX_HANDLES = 64
        private const val MAX_TRANSPORTS = 32
        private const val MAX_PATHS = 8
        // If WifiAwareManager.getCharacteristics() cannot be queried we advertise a
        // conservative total datagram frame size (14-byte header + payload) so the Rust
        // datagram layer always stays within the platform limit.
        private const val CONSERVATIVE_MAX_MESSAGE_BYTES = 64
        private const val MAX_QUEUED_MESSAGES = 64
        private const val MAX_QUEUED_BYTES = 256 * 1024
        private const val PATH_TIMEOUT_MS = 20_000L
        private const val PEER_TOMBSTONE_MS = 1_500L
        private const val OBSERVATION_INTERVAL_MS = 500L
    }

    private val appContext: Context = context.applicationContext
    private val manager: WifiAwareManager? = if (Build.VERSION.SDK_INT >= 26) {
        try {
            appContext.getSystemService(Context.WIFI_AWARE_SERVICE) as? WifiAwareManager
        } catch (_: Throwable) {
            null
        }
    } else {
        null
    }
    private val connectivityManager: ConnectivityManager? = try {
        appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    } catch (_: Throwable) {
        null
    }

    // Attachment
    private var attachedSession: WifiAwareSession? = null
    private var attaching: Boolean = false
    private var attachGeneration: Long = 0L
    private val afterAttach = ArrayList<() -> Unit>()

    // Publish
    private var wantPublish: Boolean = false
    private var publishGeneration: Long = 0L
    private var publishDescriptor: ByteArray? = null
    private var publishSession: PublishDiscoverySession? = null
    private var publishAttemptToken: Any? = null
    private var publishFailureListener: ((String) -> Unit)? = null

    // Subscribe
    private var wantSubscribe: Boolean = false
    private var subscribeGeneration: Long = 0L
    private var subscribeSession: SubscribeDiscoverySession? = null
    private var subscribeAttemptToken: Any? = null
    private var subscribeFailureListener: ((String) -> Unit)? = null

    // Discovery handles / control transports / data paths
    private class AwareHandle(
        val sourceHandle: String,
        val kind: Int,
        val session: DiscoverySession,
        val peerHandle: PeerHandle,
        var descriptor: ByteArray,
        var observed: Boolean = false,
    )

    private data class PeerRef(val kind: Int, val peer: PeerHandle)

    private data class QueuedAwareMessage(val messageId: Int, val data: ByteArray)

    private class AwareTransport(
        val transportId: String,
        val kind: Int,
        val session: DiscoverySession,
        val peerHandle: PeerHandle,
        val peerKey: PeerRef,
        val maxMessageSize: Int,
    ) {
        var closed: Boolean = false
        var inFlight: Boolean = false
        var queuedBytes: Int = 0
        val messageIds = LinkedHashSet<Int>()
        val outQueue = ArrayDeque<QueuedAwareMessage>()
    }

    private class AwarePathState(
        val pathHandle: String,
        val kind: Int,
        val session: DiscoverySession,
        val peerHandle: PeerHandle?,
        val initiator: Boolean,
        val token: Long,
        val tempSessionOwned: Boolean,
    ) {
        var network: Network? = null
        var linkProperties: LinkProperties? = null
        // Kept as Any to avoid resolving the API 29 WifiAwareNetworkInfo type on older devices.
        var info: Any? = null
        var callback: ConnectivityManager.NetworkCallback? = null
        var timeout: Runnable? = null
        var ready: Boolean = false
        var closed: Boolean = false
    }

    private class PendingAwareOpen(
        val pathHandle: String,
        val awareHandle: String?,
        val passphrase: String,
        val localPort: Int,
        val rid: ByteArray,
        val initiator: Boolean,
        val token: Long,
    ) {
        var closed: Boolean = false
        var timeout: Runnable? = null
        var tempSession: DiscoverySession? = null
        var tempSessionOwned: Boolean = false
        var transferredSession: DiscoverySession? = null
        var peerHandle: PeerHandle? = null
        // Exact subscriber peer resolved from an opaque peerRef supplied by Dart
        // (or from an unambiguous single sender on API 29/30).
        var explicitPeer: PeerHandle? = null
        var awaitingPublishPeer: Boolean = false
    }

    private val handles = LinkedHashMap<String, AwareHandle>()
    private val handleByPeer = HashMap<PeerRef, String>()
    private val transports = LinkedHashMap<String, AwareTransport>()
    private val transportByPeer = HashMap<PeerRef, String>()
    private val transportTombstones = HashMap<PeerRef, Long>()
    private val messageOwner = HashMap<Int, String>()
    private val paths = LinkedHashMap<String, AwarePathState>()
    private val pendingOpens = LinkedHashMap<String, PendingAwareOpen>()
    private val retiredSessions = LinkedHashMap<DiscoverySession, Boolean>()
    private val sessionPeers = HashMap<DiscoverySession, ArrayList<PeerHandle>>()
    // Opaque peer tokens: peerRefs[token] = PeerRef. Lets Dart round-trip the peer that
    // owns a control transport back into openAwarePath (API 29/30 publisher path).
    private val peerRefs = HashMap<String, PeerRef>()
    private val peerRefByPeer = HashMap<PeerRef, String>()
    private var peerRefSequence: Long = 0L
    private val messageSequence = AtomicInteger(1)
    private var pathSequence: Long = 0L
    private var pendingSequence: Long = 0L
    private var observationGeneration: Int = 0
    private val observeLimiter = NearbyRateLimiter(MAX_HANDLES, OBSERVATION_INTERVAL_MS)

    // ---------------------------------------------------------------------
    // Public API (main thread)
    // ---------------------------------------------------------------------

    fun startPublishing(descriptor: ByteArray, onFailed: ((String) -> Unit)? = null): Boolean {
        val capability = capabilities.check(NearbyProtocol.KEY_AWARE_CONTROL)
        if (Build.VERSION.SDK_INT < 26 || !capability.available) {
            events.emitError("aware", capability.reason ?: NearbyProtocol.REASON_UNSUPPORTED, "Wi-Fi Aware publish unavailable")
            return false
        }
        if (NearbyProtocol.parseDescriptor(descriptor) == null) {
            events.emitError("aware", NearbyProtocol.REASON_PROTOCOL_ERROR, "Invalid Aware descriptor")
            return false
        }
        val generation = ++publishGeneration
        publishFailureListener = onFailed
        // Rotate only the publish session for new discoveries. An older publish session that
        // still carries an active control stream or data path is retired, never torn down.
        publishAttemptToken = null
        val old = publishSession
        publishSession = null
        if (old != null) {
            if (sessionInUse(old)) {
                retiredSessions[old] = true
            } else {
                closeSessionQuietly(old)
                sessionPeers.remove(old)
            }
        }
        wantPublish = true
        publishDescriptor = descriptor.copyOf()
        val ok = ensureAttached { startPublishSession(generation) }
        if (!ok || !wantPublish) {
            wantPublish = false
            publishFailureListener = null
            return false
        }
        return true
    }

    fun stopPublishing(emitLost: Boolean) {
        publishFailureListener = null
        wantPublish = false
        publishGeneration += 1
        // If control transports/paths still use the publish session, keep it until they release it.
        if (publishSession != null && !sessionInUse(publishSession)) closePublishSessionInternal(emitLost)
        maybeCloseOrphanSessions()
    }

    fun startSubscribing(generation: Int = 0, onFailed: ((String) -> Unit)? = null): Boolean {
        val capability = capabilities.check(NearbyProtocol.KEY_AWARE_CONTROL)
        if (Build.VERSION.SDK_INT < 26 || !capability.available) {
            events.emitError("aware", capability.reason ?: NearbyProtocol.REASON_UNSUPPORTED, "Wi-Fi Aware subscribe unavailable")
            return false
        }
        observationGeneration = generation
        subscribeFailureListener = onFailed
        subscribeGeneration += 1
        val nativeGeneration = subscribeGeneration
        wantSubscribe = true
        // Reuse a live subscribe session (e.g. while a verified control stream keeps it pinned).
        if (subscribeSession != null) return true
        val ok = ensureAttached { startSubscribeSession(nativeGeneration) }
        if (!ok || !wantSubscribe) {
            wantSubscribe = false
            subscribeFailureListener = null
            return false
        }
        return true
    }

    fun stopSubscribing(emitLost: Boolean) {
        subscribeFailureListener = null
        wantSubscribe = false
        subscribeGeneration += 1
        if (emitLost) markObservationsLost(KIND_SUBSCRIBE)
        if (subscribeSession != null && !sessionInUse(subscribeSession)) closeSubscribeSessionInternal(emitLost = false)
        maybeCloseOrphanSessions()
        observationGeneration = 0
    }

    fun connectControl(sourceHandle: String?): TransportConnectResult {
        if (sourceHandle.isNullOrBlank()) {
            return TransportConnectResult(reason = NearbyProtocol.REASON_UNAVAILABLE, detail = "Missing Aware handle")
        }
        val handle = handles[sourceHandle]
            ?: return TransportConnectResult(reason = NearbyProtocol.REASON_UNAVAILABLE, detail = "Unknown Aware handle")
        // Active side must be a live subscriber (file sender) with a PeerHandle.
        val subscribe = subscribeSession
        if (handle.kind != KIND_SUBSCRIBE || subscribe == null || handle.session !== subscribe) {
            return TransportConnectResult(reason = NearbyProtocol.REASON_UNAVAILABLE, detail = "Aware subscribe session unavailable")
        }
        val peerKey = PeerRef(handle.kind, handle.peerHandle)
        val existingId = transportByPeer[peerKey]
        if (existingId != null && transports[existingId]?.closed == false) {
            return TransportConnectResult(reason = NearbyProtocol.REASON_BUSY, detail = "Control transport already exists")
        }
        if (transports.size >= MAX_TRANSPORTS) {
            return TransportConnectResult(reason = NearbyProtocol.REASON_BUSY, detail = "Too many Aware transports")
        }
        transportTombstones.remove(peerKey)
        val transport = AwareTransport(
            transportId = ids.next("aware-msg"),
            kind = handle.kind,
            session = handle.session,
            peerHandle = handle.peerHandle,
            peerKey = peerKey,
            maxMessageSize = maxAwareMessageSize(),
        )
        transports[transport.transportId] = transport
        transportByPeer[peerKey] = transport.transportId
        // Active side that initiates the Aware message control stream.
        events.emitControlOpened(transport.transportId, tlsClient = true, maxMessageSize = transport.maxMessageSize)
        return TransportConnectResult(transportId = transport.transportId)
    }

    fun hasTransport(transportId: String): Boolean = transports.containsKey(transportId)

    /** Returns null when the transport is unknown to Aware. */
    fun writeControl(transportId: String, data: ByteArray): Boolean? {
        val transport = transports[transportId] ?: return null
        if (transport.closed) return false
        if (data.isEmpty()) return true
        if (data.size > transport.maxMessageSize) return false
        if (transport.outQueue.size >= MAX_QUEUED_MESSAGES ||
            transport.queuedBytes + data.size > MAX_QUEUED_BYTES
        ) return false
        val messageId = messageSequence.incrementAndGet()
        val message = QueuedAwareMessage(messageId, data.copyOf())
        transport.outQueue.addLast(message)
        transport.queuedBytes += data.size
        transport.messageIds.add(messageId)
        messageOwner[messageId] = transport.transportId
        return pumpAwareSend(transport)
    }

    fun closeControl(transportId: String): Boolean {
        val transport = transports[transportId] ?: return false
        closeAwareTransport(transport, NearbyProtocol.REASON_CANCELLED)
        return true
    }

    fun hasPath(pathHandle: String): Boolean =
        paths.containsKey(pathHandle) || pendingOpens.containsKey(pathHandle)

    /** True while any Aware data path is active or being negotiated. */
    fun hasActivePath(): Boolean =
        paths.values.any { !it.closed } || pendingOpens.values.any { !it.closed }

    /**
     * F03: role-correct Wi-Fi Aware data path.
     *  - initiator == true  (file sender / subscriber): Builder(subscribeSession, peerHandle)
     *    with PSK, NEVER setPort (setPort is only legal on the publisher/server side).
     *  - initiator == false (receiver / publisher): API 31+ Builder(publishSession) with
     *    setPort(localPort); API 29/30 only exposes Builder(DiscoverySession, PeerHandle), so the
     *    publisher's peer handle learned from an incoming Aware message is used with setPort.
     * If the required role session is missing, a temporary session is started and matched
     * against the 20-byte descriptor containing the same rid for at most PATH_TIMEOUT_MS.
     */
    @TargetApi(29)
    fun openPath(
        pathHandle: String,
        awareHandle: String?,
        passphrase: String,
        localPort: Int,
        rid: String?,
        initiator: Boolean?,
        peerRef: String? = null,
    ): Boolean {
        if (pathHandle.isBlank()) return false
        if (localPort !in 1..65535 || passphrase.length !in 8..63) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_AWARE, NearbyProtocol.REASON_LINK_FAILED)
            return false
        }
        if (paths.containsKey(pathHandle) || pendingOpens.containsKey(pathHandle)) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_AWARE, NearbyProtocol.REASON_BUSY)
            return false
        }
        val capability = capabilities.check(NearbyProtocol.KEY_AWARE_DATA)
        if (Build.VERSION.SDK_INT < 29 || !capability.available || connectivityManager == null) {
            val reason = if (capability.reason == NearbyProtocol.REASON_PERMISSION_DENIED) {
                NearbyProtocol.REASON_PERMISSION_DENIED
            } else {
                NearbyProtocol.REASON_UNAVAILABLE
            }
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_AWARE, reason)
            return false
        }
        if (paths.size + pendingOpens.size >= MAX_PATHS) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_AWARE, NearbyProtocol.REASON_BUSY)
            return false
        }

        val handle = if (!awareHandle.isNullOrBlank()) handles[awareHandle] else null
        val isInitiator = initiator ?: (handle?.kind == KIND_SUBSCRIBE)
        val ridBytes = decodeRid(rid)
            ?: handle?.descriptor?.let { NearbyProtocol.parseDescriptor(it)?.rid }
            ?: publishDescriptor?.let { NearbyProtocol.parseDescriptor(it)?.rid }
        if (ridBytes == null || ridBytes.size != 16) {
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_AWARE, NearbyProtocol.REASON_LINK_FAILED)
            return false
        }

        if (isInitiator) {
            val liveHandle = handle?.takeIf {
                it.kind == KIND_SUBSCRIBE &&
                    it.session === subscribeSession &&
                    subscribeSession is SubscribeDiscoverySession &&
                    descriptorMatchesRid(it.descriptor, ridBytes)
            } ?: findSubscribeHandleForRid(ridBytes)
            val subscribe = subscribeSession
            if (liveHandle != null && subscribe is SubscribeDiscoverySession) {
                return startNetworkRequest(
                    pathHandle = pathHandle,
                    passphrase = passphrase,
                    localPort = localPort,
                    initiator = true,
                    session = subscribe,
                    peerHandle = liveHandle.peerHandle,
                    tempOwned = false,
                )
            }
            val pending = PendingAwareOpen(
                pathHandle = pathHandle,
                awareHandle = awareHandle,
                passphrase = passphrase,
                localPort = localPort,
                rid = ridBytes,
                initiator = true,
                token = ++pendingSequence,
            )
            pendingOpens[pathHandle] = pending
            armPendingTimeout(pending)
            val ok = ensureAttached { startTempSubscribe(pending) }
            if (!ok) {
                if (isPendingActive(pending)) failPending(pending, NearbyProtocol.REASON_UNAVAILABLE)
                return false
            }
            if (!isPendingActive(pending) && !paths.containsKey(pathHandle)) return false
            return true
        }

        // Publisher / responder side.
        val currentPublish = publishSession
        val currentMatches = currentPublish != null && publishDescriptor?.let {
            val parsed = NearbyProtocol.parseDescriptor(it)
            parsed != null && parsed.rid.contentEquals(ridBytes)
        } == true
        val pending = PendingAwareOpen(
            pathHandle = pathHandle,
            awareHandle = awareHandle,
            passphrase = passphrase,
            localPort = localPort,
            rid = ridBytes,
            initiator = false,
            token = ++pendingSequence,
        )
        val resolvedPeer = resolvePeerRef(peerRef)
        if (resolvedPeer != null) pending.explicitPeer = resolvedPeer
        pendingOpens[pathHandle] = pending
        armPendingTimeout(pending)
        if (currentPublish is PublishDiscoverySession && (currentMatches || publishDescriptor == null)) {
            val solePeer = sessionPeers[currentPublish]?.singleOrNull()
            continuePublishPending(
                pending,
                currentPublish,
                pending.explicitPeer ?: solePeer,
                tempOwned = false,
            )
            if (!isPendingActive(pending) && !paths.containsKey(pathHandle)) return false
            return true
        }
        val ok = ensureAttached { startTempPublish(pending) }
        if (!ok) {
            if (isPendingActive(pending)) failPending(pending, NearbyProtocol.REASON_UNAVAILABLE)
            return false
        }
        if (!isPendingActive(pending) && !paths.containsKey(pathHandle)) return false
        return true
    }

    private fun decodeRid(rid: String?): ByteArray? {
        if (rid.isNullOrBlank()) return null
        val bytes = NearbyProtocol.decodeBase64UrlNoPadding(rid) ?: return null
        if (bytes.size != 16) return null
        if (NearbyProtocol.base64UrlNoPadding(bytes) != rid) return null
        return bytes
    }

    private fun descriptorMatchesRid(descriptor: ByteArray, rid: ByteArray): Boolean {
        val parsed = NearbyProtocol.parseDescriptor(descriptor) ?: return false
        return parsed.rid.contentEquals(rid)
    }

    private fun findSubscribeHandleForRid(rid: ByteArray): AwareHandle? {
        if (subscribeSession == null) return null
        return handles.values.firstOrNull {
            it.kind == KIND_SUBSCRIBE && it.session === subscribeSession && descriptorMatchesRid(it.descriptor, rid)
        }
    }

    private fun isPendingActive(pending: PendingAwareOpen): Boolean =
        !pending.closed && pendingOpens[pending.pathHandle] === pending

    private fun armPendingTimeout(pending: PendingAwareOpen) {
        val timeout = Runnable {
            if (isPendingActive(pending)) {
                failPending(pending, NearbyProtocol.REASON_TIMEOUT)
            }
        }
        pending.timeout = timeout
        mainHandler.postDelayed(timeout, PATH_TIMEOUT_MS)
    }

    private fun closeSessionQuietly(session: DiscoverySession?) {
        if (session == null) return
        try {
            session.close()
        } catch (_: Throwable) {
        }
    }

    private fun mapAwareOpenFailure(t: Throwable): String = when (t) {
        is SecurityException -> NearbyProtocol.REASON_PERMISSION_DENIED
        is UnsupportedOperationException, is IllegalArgumentException, is IllegalStateException ->
            NearbyProtocol.REASON_UNAVAILABLE
        else -> NearbyProtocol.REASON_LINK_FAILED
    }

    private fun startTempSubscribe(pending: PendingAwareOpen) {
        if (!isPendingActive(pending)) return
        val session = attachedSession ?: return
        val config = try {
            SubscribeConfig.Builder()
                .setServiceName(NearbyProtocol.AWARE_SERVICE_NAME)
                .setSubscribeType(SubscribeConfig.SUBSCRIBE_TYPE_PASSIVE)
                .build()
        } catch (_: Throwable) {
            failPending(pending, NearbyProtocol.REASON_UNAVAILABLE)
            return
        }
        val token = pending.token
        val startedSession = AtomicReference<SubscribeDiscoverySession?>(null)
        val callback = object : DiscoverySessionCallback() {
            override fun onSubscribeStarted(session: SubscribeDiscoverySession) {
                startedSession.set(session)
                mainHandler.post {
                    if (!isPendingActive(pending) || pending.token != token) {
                        if (pending.transferredSession !== session) closeSessionQuietly(session)
                        return@post
                    }
                    pending.tempSession = session
                    pending.tempSessionOwned = true
                }
            }

            override fun onSessionConfigFailed() {
                mainHandler.post {
                    if (isPendingActive(pending) && pending.token == token) {
                        failPending(pending, NearbyProtocol.REASON_BUSY)
                    }
                }
            }

            override fun onSessionTerminated() {
                mainHandler.post {
                    if (isPendingActive(pending) && pending.token == token) {
                        failPending(pending, NearbyProtocol.REASON_UNAVAILABLE)
                    }
                }
            }

            override fun onServiceDiscovered(
                peerHandle: PeerHandle?,
                serviceSpecificInfo: ByteArray?,
                matchFilters: MutableList<ByteArray>?,
            ) {
                val copy = serviceSpecificInfo?.copyOf()
                mainHandler.post {
                    if (!isPendingActive(pending) || pending.token != token) return@post
                    val s = startedSession.get() ?: (pending.tempSession as? SubscribeDiscoverySession) ?: return@post
                    if (peerHandle == null || copy == null) return@post
                    val parsed = NearbyProtocol.parseDescriptor(copy) ?: return@post
                    if (!parsed.rid.contentEquals(pending.rid)) return@post
                    completePendingOpen(pending, s, peerHandle, tempOwned = true)
                }
            }
        }
        try {
            session.subscribe(config, callback, mainHandler)
        } catch (t: Throwable) {
            failPending(pending, mapAwareOpenFailure(t))
        }
    }

    private fun startTempPublish(pending: PendingAwareOpen) {
        if (!isPendingActive(pending)) return
        val session = attachedSession ?: return
        val descriptor = publishDescriptor?.takeIf { descriptorMatchesRid(it, pending.rid) }
            ?: NearbyProtocol.encodeDescriptor(
                NearbyProtocol.ROLE_RECEIVE,
                NearbyProtocol.CAP_AWARE_CONTROL or NearbyProtocol.CAP_AWARE_DATA,
                pending.rid,
            )
        val config = try {
            PublishConfig.Builder()
                .setServiceName(NearbyProtocol.AWARE_SERVICE_NAME)
                .setServiceSpecificInfo(descriptor.copyOf())
                .setPublishType(PublishConfig.PUBLISH_TYPE_UNSOLICITED)
                .build()
        } catch (_: Throwable) {
            failPending(pending, NearbyProtocol.REASON_UNAVAILABLE)
            return
        }
        val token = pending.token
        val startedSession = AtomicReference<PublishDiscoverySession?>(null)
        val callback = object : DiscoverySessionCallback() {
            override fun onPublishStarted(session: PublishDiscoverySession) {
                startedSession.set(session)
                mainHandler.post {
                    if (!isPendingActive(pending) || pending.token != token) {
                        if (pending.transferredSession !== session) closeSessionQuietly(session)
                        return@post
                    }
                    pending.tempSession = session
                    pending.tempSessionOwned = true
                    continuePublishPending(pending, session, pending.peerHandle, tempOwned = true)
                }
            }

            override fun onSessionConfigFailed() {
                mainHandler.post {
                    if (isPendingActive(pending) && pending.token == token) {
                        failPending(pending, NearbyProtocol.REASON_BUSY)
                    }
                }
            }

            override fun onSessionTerminated() {
                mainHandler.post {
                    if (isPendingActive(pending) && pending.token == token) {
                        failPending(pending, NearbyProtocol.REASON_UNAVAILABLE)
                    }
                }
            }

            override fun onMessageReceived(peerHandle: PeerHandle?, message: ByteArray?) {
                mainHandler.post {
                    if (!isPendingActive(pending) || pending.token != token) return@post
                    val s = (pending.tempSession as? PublishDiscoverySession) ?: startedSession.get() ?: return@post
                    if (peerHandle != null) pending.peerHandle = peerHandle
                    if (pending.tempSession == null) {
                        pending.tempSession = s
                        pending.tempSessionOwned = true
                    }
                    continuePublishPending(pending, s, peerHandle ?: pending.peerHandle, tempOwned = true)
                }
            }
        }
        try {
            session.publish(config, callback, mainHandler)
        } catch (t: Throwable) {
            failPending(pending, mapAwareOpenFailure(t))
        }
    }

    private fun continuePublishPending(
        pending: PendingAwareOpen,
        session: PublishDiscoverySession,
        peerHandle: PeerHandle?,
        tempOwned: Boolean,
    ) {
        if (!isPendingActive(pending)) {
            if (tempOwned && pending.transferredSession !== session) closeSessionQuietly(session)
            return
        }
        val effectivePeer = pending.explicitPeer ?: peerHandle ?: pending.peerHandle
        if (Build.VERSION.SDK_INT < 31 && effectivePeer == null) {
            // API 29/30 only exposes Builder(DiscoverySession, PeerHandle) for publishers.
            // Wait (bounded by the 20s path timeout) for the subscriber's Aware message to
            // provide the publisher-side PeerHandle, or fail cleanly without protocolError.
            pending.awaitingPublishPeer = true
            return
        }
        completePendingOpen(pending, session, effectivePeer, tempOwned)
    }

    private fun maybeContinuePublishPending(peerHandle: PeerHandle?) {
        val current = publishSession as? PublishDiscoverySession ?: return
        val knownPeers = sessionPeers[current]
        val solePeer = if (knownPeers != null && knownPeers.size == 1) knownPeers[0] else null
        for (pending in pendingOpens.values.toList()) {
            if (pending.closed || pending.initiator || !pending.awaitingPublishPeer || pending.tempSession != null) continue
            // API 29/30 has no peer handle in Builder(session); never guess with multiple
            // subscribers unless the exact peer was supplied via peerRef.
            val candidate = pending.explicitPeer ?: run {
                if (pending.explicitPeer != null) return@run null
                if (peerHandle == null) return@run null
                if (knownPeers == null || knownPeers.size <= 1) peerHandle else solePeer
            }
            if (candidate == null) continue
            pending.awaitingPublishPeer = false
            continuePublishPending(pending, current, candidate, tempOwned = false)
        }
    }

    private fun completePendingOpen(
        pending: PendingAwareOpen,
        session: DiscoverySession,
        peerHandle: PeerHandle?,
        tempOwned: Boolean,
    ) {
        if (!isPendingActive(pending)) {
            if (tempOwned && pending.transferredSession !== session) closeSessionQuietly(session)
            return
        }
        pending.closed = true
        pendingOpens.remove(pending.pathHandle)
        pending.timeout?.let { mainHandler.removeCallbacks(it) }
        pending.timeout = null
        if (tempOwned) pending.transferredSession = session
        pending.tempSession = null
        pending.tempSessionOwned = false
        startNetworkRequest(
            pathHandle = pending.pathHandle,
            passphrase = pending.passphrase,
            localPort = pending.localPort,
            initiator = pending.initiator,
            session = session,
            peerHandle = peerHandle,
            tempOwned = tempOwned,
        )
        maybeCloseOrphanSessions()
    }

    private fun failPending(pending: PendingAwareOpen, reason: String) {
        if (pending.closed) return
        pending.closed = true
        if (pendingOpens[pending.pathHandle] === pending) pendingOpens.remove(pending.pathHandle)
        pending.timeout?.let { mainHandler.removeCallbacks(it) }
        pending.timeout = null
        val temp = pending.tempSession
        pending.tempSession = null
        val owned = pending.tempSessionOwned
        pending.tempSessionOwned = false
        if (owned && temp != null && pending.transferredSession !== temp) closeSessionQuietly(temp)
        events.emitLinkFailed(pending.pathHandle, NearbyProtocol.KIND_AWARE, reason)
        maybeCloseOrphanSessions()
    }

    private fun cancelPending(pending: PendingAwareOpen, emitClosed: Boolean) {
        if (pending.closed) return
        pending.closed = true
        if (pendingOpens[pending.pathHandle] === pending) pendingOpens.remove(pending.pathHandle)
        pending.timeout?.let { mainHandler.removeCallbacks(it) }
        pending.timeout = null
        val temp = pending.tempSession
        pending.tempSession = null
        val owned = pending.tempSessionOwned
        pending.tempSessionOwned = false
        if (owned && temp != null && pending.transferredSession !== temp) closeSessionQuietly(temp)
        if (emitClosed) events.emitPathClosed(pending.pathHandle)
        maybeCloseOrphanSessions()
    }

    @TargetApi(31)
    private fun buildPublisherSpecifierApi31(
        session: PublishDiscoverySession,
        passphrase: String,
        localPort: Int,
    ): WifiAwareNetworkSpecifier =
        WifiAwareNetworkSpecifier.Builder(session)
            .setPskPassphrase(passphrase)
            .setPort(localPort)
            .build()

    @Suppress("DEPRECATION")
    private fun startNetworkRequest(
        pathHandle: String,
        passphrase: String,
        localPort: Int,
        initiator: Boolean,
        session: DiscoverySession,
        peerHandle: PeerHandle?,
        tempOwned: Boolean,
    ): Boolean {
        fun cleanupTemp() {
            if (tempOwned) closeSessionQuietly(session)
        }
        if (paths.containsKey(pathHandle)) {
            cleanupTemp()
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_AWARE, NearbyProtocol.REASON_BUSY)
            return false
        }
        val specifier = try {
            if (initiator) {
                if (session !is SubscribeDiscoverySession || peerHandle == null) {
                    throw IllegalStateException("Missing subscriber session or peer handle")
                }
                // Initiator/subscriber MUST NOT setPort; the port is declared by the publisher.
                WifiAwareNetworkSpecifier.Builder(session, peerHandle)
                    .setPskPassphrase(passphrase)
                    .build()
            } else {
                if (session !is PublishDiscoverySession) {
                    throw IllegalStateException("Missing publish discovery session")
                }
                if (Build.VERSION.SDK_INT >= 31) {
                    buildPublisherSpecifierApi31(session, passphrase, localPort)
                } else {
                    if (peerHandle == null) {
                        throw IllegalStateException("Publisher peer handle unavailable on API 29/30")
                    }
                    WifiAwareNetworkSpecifier.Builder(session, peerHandle)
                        .setPskPassphrase(passphrase)
                        .setPort(localPort)
                        .build()
                }
            }
        } catch (t: Throwable) {
            cleanupTemp()
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_AWARE, mapAwareOpenFailure(t))
            return false
        }
        val request = try {
            NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI_AWARE)
                .setNetworkSpecifier(specifier)
                .build()
        } catch (t: Throwable) {
            cleanupTemp()
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_AWARE, mapAwareOpenFailure(t))
            return false
        }

        val kind = if (initiator) KIND_SUBSCRIBE else KIND_PUBLISH
        val token = ++pathSequence
        val state = AwarePathState(pathHandle, kind, session, peerHandle, initiator, token, tempOwned)
        paths[pathHandle] = state
        val timeout = Runnable {
            if (state.token == token && !state.closed) {
                failPath(state, NearbyProtocol.REASON_TIMEOUT, unregister = true)
            }
        }
        state.timeout = timeout
        mainHandler.postDelayed(timeout, PATH_TIMEOUT_MS)
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                mainHandler.post {
                    if (!isPathActive(state)) return@post
                    state.network = network
                    evaluatePath(state)
                }
            }

            override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) {
                mainHandler.post {
                    if (!isPathActive(state)) return@post
                    state.network = network
                    val transportInfo = networkCapabilities.transportInfo
                    if (transportInfo is WifiAwareNetworkInfo) {
                        state.info = transportInfo
                    }
                    evaluatePath(state)
                }
            }

            override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                mainHandler.post {
                    if (!isPathActive(state)) return@post
                    state.linkProperties = linkProperties
                    evaluatePath(state)
                }
            }

            override fun onLost(network: Network) {
                mainHandler.post {
                    if (!isPathActive(state)) return@post
                    if (state.network == null || state.network == network) {
                        failPath(state, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, unregister = true)
                    }
                }
            }

            override fun onUnavailable() {
                mainHandler.post {
                    if (!isPathActive(state)) return@post
                    failPath(state, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, unregister = true)
                }
            }
        }
        state.callback = callback
        val cm = connectivityManager
        if (cm == null) {
            state.closed = true
            paths.remove(pathHandle)
            mainHandler.removeCallbacks(timeout)
            state.timeout = null
            state.callback = null
            cleanupTemp()
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_AWARE, NearbyProtocol.REASON_UNAVAILABLE)
            maybeCloseOrphanSessions()
            return false
        }
        return try {
            cm.requestNetwork(request, callback, mainHandler)
            true
        } catch (t: Throwable) {
            state.closed = true
            paths.remove(pathHandle)
            mainHandler.removeCallbacks(timeout)
            state.timeout = null
            state.callback = null
            cleanupTemp()
            events.emitLinkFailed(pathHandle, NearbyProtocol.KIND_AWARE, mapAwareOpenFailure(t))
            maybeCloseOrphanSessions()
            false
        }
    }

    fun closePath(pathHandle: String, emitClosed: Boolean): Boolean {
        val pending = pendingOpens[pathHandle]
        if (pending != null) {
            cancelPending(pending, emitClosed)
            return true
        }
        val state = paths[pathHandle] ?: return false
        if (state.closed) return false
        state.closed = true
        paths.remove(pathHandle)
        state.timeout?.let { mainHandler.removeCallbacks(it) }
        state.timeout = null
        val callback = state.callback
        state.callback = null
        if (callback != null) {
            try {
                connectivityManager?.unregisterNetworkCallback(callback)
            } catch (_: Throwable) {
            }
        }
        if (state.tempSessionOwned) closeSessionQuietly(state.session)
        if (emitClosed) events.emitPathClosed(pathHandle)
        maybeCloseOrphanSessions()
        return true
    }

    fun dispose() {
        publishFailureListener = null
        subscribeFailureListener = null
        wantPublish = false
        wantSubscribe = false
        publishGeneration += 1
        subscribeGeneration += 1
        attachGeneration += 1
        afterAttach.clear()
        for (pending in pendingOpens.values.toList()) {
            pending.closed = true
            pending.timeout?.let { mainHandler.removeCallbacks(it) }
            pending.timeout = null
            val temp = pending.tempSession
            pending.tempSession = null
            if (pending.tempSessionOwned && temp != null && pending.transferredSession !== temp) {
                closeSessionQuietly(temp)
            }
            pending.tempSessionOwned = false
        }
        pendingOpens.clear()
        for (state in paths.values.toList()) {
            state.closed = true
            state.timeout?.let { mainHandler.removeCallbacks(it) }
            state.timeout = null
            val callback = state.callback
            state.callback = null
            if (callback != null) {
                try {
                    connectivityManager?.unregisterNetworkCallback(callback)
                } catch (_: Throwable) {
                }
            }
            if (state.tempSessionOwned) closeSessionQuietly(state.session)
        }
        paths.clear()
        for (transport in transports.values.toList()) {
            closeAwareTransport(transport, NearbyProtocol.REASON_CANCELLED, updateOrphans = false)
        }
        publishAttemptToken = null
        subscribeAttemptToken = null
        closePublishSessionInternal(emitLost = false)
        closeSubscribeSessionInternal(emitLost = false)
        for (session in retiredSessions.keys.toList()) closeSessionQuietly(session)
        retiredSessions.clear()
        sessionPeers.clear()
        val attached = attachedSession
        attachedSession = null
        attaching = false
        afterAttach.clear()
        if (attached != null) {
            try {
                attached.close()
            } catch (_: Throwable) {
            }
        }
        handles.clear()
        handleByPeer.clear()
        transportTombstones.clear()
        peerRefs.clear()
        peerRefByPeer.clear()
        messageOwner.clear()
        observeLimiter.reset()
    }

    // ---------------------------------------------------------------------
    // Attachment + publish/subscribe sessions
    // ---------------------------------------------------------------------

    private fun ensureAttached(action: () -> Unit): Boolean {
        if (attachedSession != null) {
            action()
            return true
        }
        val mgr = manager
        if (mgr == null) {
            events.emitError("aware", NearbyProtocol.REASON_UNSUPPORTED, "Wi-Fi Aware unavailable")
            return false
        }
        if (attaching) {
            afterAttach.add(action)
            return true
        }
        attaching = true
        val token = ++attachGeneration
        val callback = object : AttachCallback() {
            override fun onAttached(session: WifiAwareSession) {
                mainHandler.post {
                    if (token != attachGeneration) {
                        try {
                            session.close()
                        } catch (_: Throwable) {
                        }
                        return@post
                    }
                    attaching = false
                    if (attachedSession != null) {
                        try {
                            session.close()
                        } catch (_: Throwable) {
                        }
                        runPendingAttach()
                        return@post
                    }
                    if (!wantPublish && !wantSubscribe && transports.isEmpty() && paths.isEmpty() && pendingOpens.isEmpty()) {
                        try {
                            session.close()
                        } catch (_: Throwable) {
                        }
                        afterAttach.clear()
                        return@post
                    }
                    attachedSession = session
                    runPendingAttach()
                }
            }

            override fun onAttachFailed() {
                mainHandler.post {
                    if (token != attachGeneration) return@post
                    attaching = false
                    afterAttach.clear()
                    wantPublish = false
                    wantSubscribe = false
                    val publishListener = publishFailureListener
                    val subscribeListener = subscribeFailureListener
                    publishFailureListener = null
                    subscribeFailureListener = null
                    events.emitError("aware", NearbyProtocol.REASON_BUSY, "Unable to attach Wi-Fi Aware session")
                    failAllPendingOpens(NearbyProtocol.REASON_UNAVAILABLE)
                    events.emitCapabilitiesChanged()
                    publishListener?.invoke(NearbyProtocol.REASON_BUSY)
                    subscribeListener?.invoke(NearbyProtocol.REASON_BUSY)
                }
            }

            override fun onAwareSessionTerminated() {
                mainHandler.post {
                    if (token == attachGeneration) handleAwareSessionLost()
                }
            }
        }
        return try {
            mgr.attach(callback, mainHandler)
            true
        } catch (t: Throwable) {
            attaching = false
            afterAttach.clear()
            events.emitError(
                "aware",
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_BUSY,
                "Unable to attach Wi-Fi Aware session",
            )
            failAllPendingOpens(
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_UNAVAILABLE,
            )
            events.emitCapabilitiesChanged()
            false
        }
    }

    private fun failAllPendingOpens(reason: String) {
        for (pending in pendingOpens.values.toList()) {
            failPending(pending, reason)
        }
    }

    private fun runPendingAttach() {
        if (afterAttach.isEmpty()) return
        val actions = afterAttach.toList()
        afterAttach.clear()
        for (action in actions) {
            try {
                action()
            } catch (_: Throwable) {
            }
        }
    }

    private fun startPublishSession(generation: Long) {
        if (!wantPublish || generation != publishGeneration) return
        val session = attachedSession ?: return
        if (publishSession != null) return
        val descriptor = publishDescriptor ?: return
        val config = try {
            PublishConfig.Builder()
                .setServiceName(NearbyProtocol.AWARE_SERVICE_NAME)
                .setServiceSpecificInfo(descriptor.copyOf())
                .setPublishType(PublishConfig.PUBLISH_TYPE_UNSOLICITED)
                .build()
        } catch (_: Throwable) {
            wantPublish = false
            publishFailureListener = null
            events.emitError("aware", NearbyProtocol.REASON_UNSUPPORTED, "Wi-Fi Aware publish config rejected")
            events.emitCapabilitiesChanged()
            maybeCloseOrphanSessions()
            return
        }
        val attemptToken = Any()
        publishAttemptToken = attemptToken
        val startedSession = AtomicReference<PublishDiscoverySession?>(null)
        val callback = object : DiscoverySessionCallback() {
            override fun onPublishStarted(session: PublishDiscoverySession) {
                startedSession.set(session)
                mainHandler.post {
                    if (generation != publishGeneration || !wantPublish || publishAttemptToken !== attemptToken) {
                        closeSessionQuietly(session)
                        return@post
                    }
                    publishSession = session
                }
            }

            override fun onSessionConfigFailed() {
                mainHandler.post {
                    if (publishAttemptToken !== attemptToken) return@post
                    publishAttemptToken = null
                    wantPublish = false
                    publishSession = null
                    val listener = publishFailureListener
                    publishFailureListener = null
                    events.emitError("aware", NearbyProtocol.REASON_BUSY, "Wi-Fi Aware publish failed")
                    events.emitCapabilitiesChanged()
                    maybeCloseOrphanSessions()
                    listener?.invoke(NearbyProtocol.REASON_BUSY)
                }
            }

            override fun onSessionTerminated() {
                mainHandler.post {
                    if (publishAttemptToken !== attemptToken) {
                        startedSession.get()?.let { handleRetiredSessionTerminated(it) }
                        return@post
                    }
                    handlePublishTerminated()
                }
            }

            override fun onMessageReceived(peerHandle: PeerHandle?, message: ByteArray?) {
                val copy = message?.copyOf()
                val sourceSession = startedSession.get()
                mainHandler.post {
                    val s = sourceSession ?: return@post
                    if (peerHandle != null) recordSessionPeer(s, peerHandle)
                    if (publishSession === s || retiredSessions.containsKey(s)) {
                        handleIncomingMessage(KIND_PUBLISH, peerHandle, copy, s)
                        if (publishSession === s) maybeContinuePublishPending(peerHandle)
                    }
                }
            }

            override fun onMessageSendSucceeded(messageId: Int) {
                mainHandler.post { handleMessageSucceeded(messageId) }
            }

            override fun onMessageSendFailed(messageId: Int) {
                mainHandler.post { handleMessageFailed(messageId) }
            }
        }
        try {
            session.publish(config, callback, mainHandler)
        } catch (t: Throwable) {
            if (publishAttemptToken === attemptToken) publishAttemptToken = null
            wantPublish = false
            publishFailureListener = null
            events.emitError(
                "aware",
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_BUSY,
                "Unable to start Wi-Fi Aware publish",
            )
            events.emitCapabilitiesChanged()
            maybeCloseOrphanSessions()
        }
    }

    private fun startSubscribeSession(generation: Long) {
        if (!wantSubscribe || generation != subscribeGeneration) return
        val session = attachedSession ?: return
        if (subscribeSession != null) return
        val config = try {
            SubscribeConfig.Builder()
                .setServiceName(NearbyProtocol.AWARE_SERVICE_NAME)
                .setSubscribeType(SubscribeConfig.SUBSCRIBE_TYPE_PASSIVE)
                .build()
        } catch (_: Throwable) {
            wantSubscribe = false
            subscribeFailureListener = null
            events.emitError("aware", NearbyProtocol.REASON_UNSUPPORTED, "Wi-Fi Aware subscribe config rejected")
            events.emitCapabilitiesChanged()
            maybeCloseOrphanSessions()
            return
        }
        val attemptToken = Any()
        subscribeAttemptToken = attemptToken
        val startedSession = AtomicReference<SubscribeDiscoverySession?>(null)
        val callback = object : DiscoverySessionCallback() {
            override fun onSubscribeStarted(session: SubscribeDiscoverySession) {
                startedSession.set(session)
                mainHandler.post {
                    if (generation != subscribeGeneration || !wantSubscribe || subscribeAttemptToken !== attemptToken) {
                        closeSessionQuietly(session)
                        return@post
                    }
                    subscribeSession = session
                }
            }

            override fun onSessionConfigFailed() {
                mainHandler.post {
                    if (subscribeAttemptToken !== attemptToken) return@post
                    subscribeAttemptToken = null
                    wantSubscribe = false
                    subscribeSession = null
                    val listener = subscribeFailureListener
                    subscribeFailureListener = null
                    events.emitError("aware", NearbyProtocol.REASON_BUSY, "Wi-Fi Aware subscribe failed")
                    events.emitCapabilitiesChanged()
                    maybeCloseOrphanSessions()
                    listener?.invoke(NearbyProtocol.REASON_BUSY)
                }
            }

            override fun onSessionTerminated() {
                mainHandler.post {
                    if (subscribeAttemptToken !== attemptToken) {
                        startedSession.get()?.let { handleRetiredSessionTerminated(it) }
                        return@post
                    }
                    handleSubscribeTerminated()
                }
            }

            override fun onServiceDiscovered(
                peerHandle: PeerHandle?,
                serviceSpecificInfo: ByteArray?,
                matchFilters: MutableList<ByteArray>?,
            ) {
                val copy = serviceSpecificInfo?.copyOf()
                val sourceSession = startedSession.get()
                mainHandler.post {
                    if (subscribeAttemptToken !== attemptToken || !wantSubscribe) return@post
                    val s = sourceSession ?: return@post
                    if (subscribeSession !== s) return@post
                    handleServiceDiscovered(peerHandle, copy, s)
                }
            }

            override fun onServiceLost(peerHandle: PeerHandle, reason: Int) {
                val sourceSession = startedSession.get()
                mainHandler.post {
                    if (subscribeAttemptToken !== attemptToken || !wantSubscribe) return@post
                    if (sourceSession == null || subscribeSession !== sourceSession) return@post
                    handleServiceLost(peerHandle)
                }
            }

            override fun onMessageReceived(peerHandle: PeerHandle?, message: ByteArray?) {
                val copy = message?.copyOf()
                val sourceSession = startedSession.get()
                mainHandler.post {
                    val s = sourceSession ?: return@post
                    if (subscribeSession === s || retiredSessions.containsKey(s)) {
                        handleIncomingMessage(KIND_SUBSCRIBE, peerHandle, copy, s)
                    }
                }
            }

            override fun onMessageSendSucceeded(messageId: Int) {
                mainHandler.post { handleMessageSucceeded(messageId) }
            }

            override fun onMessageSendFailed(messageId: Int) {
                mainHandler.post { handleMessageFailed(messageId) }
            }
        }
        try {
            session.subscribe(config, callback, mainHandler)
        } catch (t: Throwable) {
            if (subscribeAttemptToken === attemptToken) subscribeAttemptToken = null
            wantSubscribe = false
            subscribeFailureListener = null
            events.emitError(
                "aware",
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_BUSY,
                "Unable to start Wi-Fi Aware subscribe",
            )
            events.emitCapabilitiesChanged()
            maybeCloseOrphanSessions()
        }
    }

    // ---------------------------------------------------------------------
    // Discovery handles
    // ---------------------------------------------------------------------

    private fun handleServiceDiscovered(peerHandle: PeerHandle?, bytes: ByteArray?, sourceSession: DiscoverySession) {
        if (peerHandle == null) return
        val current = subscribeSession ?: return
        if (!wantSubscribe || sourceSession !== current) return
        val now = SystemClock.elapsedRealtime()
        if (bytes == null || NearbyProtocol.parseDescriptor(bytes) == null) {
            // The service name matched but the 20 byte descriptor is absent or malformed.
            if (observeLimiter.allow("invalid-${peerHandle.hashCode()}", now)) {
                events.emitError("aware", NearbyProtocol.REASON_UNSUPPORTED, "Unsupported Wi-Fi Aware service info")
            }
            return
        }
        val peerKey = PeerRef(KIND_SUBSCRIBE, peerHandle)
        var handle = handleByPeer[peerKey]?.let { handles[it] }
        if (handle == null) {
            if (handles.size >= MAX_HANDLES) pruneOldestHandle()
            if (handles.size >= MAX_HANDLES) {
                if (observeLimiter.allow("full-${peerHandle.hashCode()}", now)) {
                    events.emitError("aware", NearbyProtocol.REASON_BUSY, "Too many Aware peers")
                }
                return
            }
            val session = current
            val sourceHandle = ids.next("aware")
            handle = AwareHandle(sourceHandle, KIND_SUBSCRIBE, session, peerHandle, bytes.copyOf())
            handles[sourceHandle] = handle
            handleByPeer[peerKey] = sourceHandle
        } else {
            if (!handle.descriptor.contentEquals(bytes)) {
                handle.descriptor = bytes.copyOf()
                observeLimiter.remove(handle.sourceHandle)
            }
            if (handle.session !== subscribeSession) return
        }
        val wasObserved = handle.observed
        handle.observed = true
        if (!wasObserved) observeLimiter.remove(handle.sourceHandle)
        if (observeLimiter.allow(handle.sourceHandle, now)) {
            events.emitObservation(
                source = NearbyProtocol.SOURCE_AWARE,
                sourceHandle = handle.sourceHandle,
                descriptor = handle.descriptor,
                generation = observationGeneration,
            )
        }
    }

    private fun handleServiceLost(peerHandle: PeerHandle?) {
        if (peerHandle == null) return
        val peerKey = PeerRef(KIND_SUBSCRIBE, peerHandle)
        val handle = handleByPeer[peerKey]?.let { handles[it] } ?: return
        if (handle.observed) {
            handle.observed = false
            events.emitObservationLost(NearbyProtocol.SOURCE_AWARE, handle.sourceHandle, observationGeneration)
        }
    }

    private fun markObservationsLost(kind: Int) {
        for (handle in handles.values) {
            if (handle.kind == kind && handle.observed) {
                handle.observed = false
                events.emitObservationLost(NearbyProtocol.SOURCE_AWARE, handle.sourceHandle, observationGeneration)
            }
        }
    }

    private fun pruneOldestHandle() {
        val victim = handles.values.firstOrNull()
        if (victim != null) removeHandle(victim, emitLost = true)
    }

    private fun removeHandle(handle: AwareHandle, emitLost: Boolean) {
        handles.remove(handle.sourceHandle)
        val peerKey = PeerRef(handle.kind, handle.peerHandle)
        if (handleByPeer[peerKey] == handle.sourceHandle) handleByPeer.remove(peerKey)
        observeLimiter.remove(handle.sourceHandle)
        if (emitLost && handle.observed) {
            events.emitObservationLost(NearbyProtocol.SOURCE_AWARE, handle.sourceHandle, observationGeneration)
        }
    }

    private fun removeHandlesOfKind(kind: Int, emitLost: Boolean) {
        for (handle in handles.values.filter { it.kind == kind }.toList()) {
            removeHandle(handle, emitLost)
        }
    }

    // ---------------------------------------------------------------------
    // Control transports (discovery messages)
    // ---------------------------------------------------------------------

    private fun handleIncomingMessage(
        kind: Int,
        peerHandle: PeerHandle?,
        message: ByteArray?,
        sourceSession: DiscoverySession,
    ) {
        if (peerHandle == null || message == null) return
        if (message.isEmpty()) return
        val maxMessageSize = maxAwareMessageSize()
        if (message.size > maxMessageSize) {
            events.emitError("aware", NearbyProtocol.REASON_LINK_FAILED, "Aware message exceeds limit")
            return
        }
        val peerKey = PeerRef(kind, peerHandle)
        val existingId = transportByPeer[peerKey]
        val existing = if (existingId != null) transports[existingId] else null
        if (existing != null && !existing.closed) {
            // Existing bound transports keep their own (possibly retired) session alive across
            // advertising rid rotation; each incoming message is delivered as one complete event.
            events.emitControlBytes(existing.transportId, message.copyOf())
            return
        }
        val session = if (kind == KIND_PUBLISH) publishSession else subscribeSession
        if (session == null || sourceSession !== session) return
        val deadUntil = transportTombstones[peerKey]
        if (deadUntil != null && SystemClock.elapsedRealtime() < deadUntil) return
        if (transports.size >= MAX_TRANSPORTS) {
            events.emitError("aware", NearbyProtocol.REASON_BUSY, "Too many Aware control transports")
            return
        }
        transportTombstones.remove(peerKey)
        val transport = AwareTransport(
            transportId = ids.next("aware-msg"),
            kind = kind,
            session = session,
            peerHandle = peerHandle,
            peerKey = peerKey,
            maxMessageSize = maxMessageSize,
        )
        transports[transport.transportId] = transport
        transportByPeer[peerKey] = transport.transportId
        // Passive side: the transport was created by an incoming first message.
        events.emitControlOpened(
            transport.transportId,
            tlsClient = false,
            maxMessageSize = transport.maxMessageSize,
            peerRef = peerRefFor(PeerRef(kind, peerHandle)),
        )
        events.emitControlBytes(transport.transportId, message.copyOf())
    }

    /** Serial, whole-message Aware send queue pump. Returns false when the first send throws. */
    private fun pumpAwareSend(transport: AwareTransport): Boolean {
        if (transport.closed) return false
        if (transport.inFlight) return true
        val next = transport.outQueue.firstOrNull() ?: return true
        transport.inFlight = true
        return try {
            transport.session.sendMessage(transport.peerHandle, next.messageId, next.data.copyOf())
            transport.outQueue.removeFirst()
            transport.queuedBytes -= next.data.size
            true
        } catch (_: Throwable) {
            transport.inFlight = false
            if (transport.outQueue.isNotEmpty() && transport.outQueue.first().messageId == next.messageId) {
                transport.outQueue.removeFirst()
                transport.queuedBytes -= next.data.size
            }
            transport.messageIds.remove(next.messageId)
            messageOwner.remove(next.messageId)
            closeAwareTransport(transport, NearbyProtocol.REASON_LINK_FAILED)
            false
        }
    }

    private fun handleMessageSucceeded(messageId: Int) {
        val owner = messageOwner.remove(messageId) ?: return
        val transport = transports[owner] ?: return
        transport.messageIds.remove(messageId)
        transport.inFlight = false
        pumpAwareSend(transport)
    }

    private fun handleMessageFailed(messageId: Int) {
        val owner = messageOwner.remove(messageId) ?: return
        val transport = transports[owner] ?: return
        transport.messageIds.remove(messageId)
        transport.inFlight = false
        closeAwareTransport(transport, NearbyProtocol.REASON_LINK_FAILED)
    }

    private fun closeAwareTransport(
        transport: AwareTransport,
        reason: String,
        updateOrphans: Boolean = true,
    ) {
        if (transport.closed) return
        transport.closed = true
        transports.remove(transport.transportId)
        if (transportByPeer[transport.peerKey] == transport.transportId) {
            transportByPeer.remove(transport.peerKey)
        }
        for (messageId in transport.messageIds) messageOwner.remove(messageId)
        transport.messageIds.clear()
        transport.outQueue.clear()
        transport.queuedBytes = 0
        transport.inFlight = false
        transportTombstones[transport.peerKey] = SystemClock.elapsedRealtime() + PEER_TOMBSTONE_MS
        events.emitControlClosed(transport.transportId, reason)
        if (updateOrphans) maybeCloseOrphanSessions()
    }

    private fun closeTransportsForKind(kind: Int, reason: String, updateOrphans: Boolean) {
        for (transport in transports.values.filter { it.kind == kind }.toList()) {
            closeAwareTransport(transport, reason, updateOrphans)
        }
    }

    private fun sessionInUse(session: DiscoverySession?): Boolean {
        if (session == null) return false
        if (transports.values.any { !it.closed && it.session === session }) return true
        if (paths.values.any { !it.closed && it.session === session }) return true
        return false
    }

    private fun recordSessionPeer(session: DiscoverySession, peerHandle: PeerHandle) {
        val list = sessionPeers.getOrPut(session) { ArrayList() }
        if (list.none { it == peerHandle }) {
            if (list.size >= MAX_HANDLES) list.removeAt(0)
            list.add(peerHandle)
        }
    }

    private fun peerRefFor(peerKey: PeerRef): String {
        peerRefByPeer[peerKey]?.let { return it }
        if (peerRefs.size >= 512) {
            peerRefs.clear()
            peerRefByPeer.clear()
        }
        val token = "aware-peer-${++peerRefSequence}"
        peerRefs[token] = peerKey
        peerRefByPeer[peerKey] = token
        return token
    }

    private fun resolvePeerRef(peerRef: String?): PeerHandle? {
        if (peerRef.isNullOrBlank()) return null
        return peerRefs[peerRef]?.peer
    }

    private fun maxAwareMessageSize(): Int {
        if (Build.VERSION.SDK_INT >= 29) {
            try {
                val characteristics = manager?.characteristics
                // Characteristics.getMaxServiceSpecificInfoLength() is the documented maximum
                // byte length for both service specific info and DiscoverySession.sendMessage.
                val length = characteristics?.maxServiceSpecificInfoLength ?: 0
                if (length >= 15) return length.coerceAtMost(65535)
            } catch (_: Throwable) {
            }
        }
        return CONSERVATIVE_MAX_MESSAGE_BYTES
    }

    // ---------------------------------------------------------------------
    // Session teardown
    // ---------------------------------------------------------------------

    private fun handlePublishTerminated() {
        val listener = publishFailureListener
        publishFailureListener = null
        val terminatedSession = publishSession
        publishAttemptToken = null
        publishSession = null
        wantPublish = false
        publishGeneration += 1
        for (pending in pendingOpens.values.toList()) {
            if (!pending.initiator && pending.tempSession == null) {
                failPending(pending, NearbyProtocol.REASON_UNAVAILABLE)
            }
        }
        closeTransportsForSession(terminatedSession, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, updateOrphans = false)
        failPathsForSession(terminatedSession, NearbyProtocol.REASON_NETWORK_UNAVAILABLE)
        if (terminatedSession != null) sessionPeers.remove(terminatedSession)
        events.emitError("aware", NearbyProtocol.REASON_DISABLED, "Wi-Fi Aware publish session ended")
        events.emitCapabilitiesChanged()
        maybeCloseOrphanSessions()
        listener?.invoke(NearbyProtocol.REASON_DISABLED)
    }

    private fun handleSubscribeTerminated() {
        val listener = subscribeFailureListener
        subscribeFailureListener = null
        val terminatedSession = subscribeSession
        subscribeAttemptToken = null
        subscribeSession = null
        wantSubscribe = false
        subscribeGeneration += 1
        markObservationsLost(KIND_SUBSCRIBE)
        observationGeneration = 0
        closeTransportsForSession(terminatedSession, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, updateOrphans = false)
        failPathsForSession(terminatedSession, NearbyProtocol.REASON_NETWORK_UNAVAILABLE)
        if (terminatedSession != null) sessionPeers.remove(terminatedSession)
        removeHandlesOfKind(KIND_SUBSCRIBE, emitLost = false)
        events.emitError("aware", NearbyProtocol.REASON_DISABLED, "Wi-Fi Aware subscribe session ended")
        events.emitCapabilitiesChanged()
        maybeCloseOrphanSessions()
        listener?.invoke(NearbyProtocol.REASON_DISABLED)
    }

    private fun handleAwareSessionLost() {
        val publishListener = publishFailureListener
        val subscribeListener = subscribeFailureListener
        publishFailureListener = null
        subscribeFailureListener = null
        attachGeneration += 1
        attaching = false
        afterAttach.clear()
        wantPublish = false
        wantSubscribe = false
        publishGeneration += 1
        subscribeGeneration += 1
        publishAttemptToken = null
        subscribeAttemptToken = null
        val oldPublish = publishSession
        val oldSubscribe = subscribeSession
        publishSession = null
        subscribeSession = null
        attachedSession = null
        markObservationsLost(KIND_SUBSCRIBE)
        observationGeneration = 0
        failAllPendingOpens(NearbyProtocol.REASON_UNAVAILABLE)
        closeTransportsForKind(KIND_PUBLISH, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, updateOrphans = false)
        closeTransportsForKind(KIND_SUBSCRIBE, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, updateOrphans = false)
        failAllPaths(NearbyProtocol.REASON_NETWORK_UNAVAILABLE)
        for (retired in retiredSessions.keys.toList()) closeSessionQuietly(retired)
        retiredSessions.clear()
        sessionPeers.clear()
        removeHandlesOfKind(KIND_PUBLISH, emitLost = false)
        removeHandlesOfKind(KIND_SUBSCRIBE, emitLost = false)
        try {
            oldPublish?.close()
        } catch (_: Throwable) {
        }
        try {
            oldSubscribe?.close()
        } catch (_: Throwable) {
        }
        events.emitError("aware", NearbyProtocol.REASON_DISABLED, "Wi-Fi Aware session ended")
        events.emitCapabilitiesChanged()
        publishListener?.invoke(NearbyProtocol.REASON_DISABLED)
        subscribeListener?.invoke(NearbyProtocol.REASON_DISABLED)
    }

    private fun closePublishSessionInternal(emitLost: Boolean) {
        publishAttemptToken = null
        val session = publishSession
        publishSession = null
        if (session != null) {
            sessionPeers.remove(session)
            closeSessionQuietly(session)
        }
        removeHandlesOfKind(KIND_PUBLISH, emitLost)
    }

    private fun closeSubscribeSessionInternal(emitLost: Boolean) {
        subscribeAttemptToken = null
        val session = subscribeSession
        subscribeSession = null
        if (session != null) {
            sessionPeers.remove(session)
            closeSessionQuietly(session)
        }
        removeHandlesOfKind(KIND_SUBSCRIBE, emitLost)
    }

    private fun handleRetiredSessionTerminated(session: DiscoverySession) {
        val wasRetired = retiredSessions.remove(session) != null
        if (!wasRetired) return
        sessionPeers.remove(session)
        for (transport in transports.values.filter { it.session === session }.toList()) {
            closeAwareTransport(transport, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, updateOrphans = false)
        }
        for (state in paths.values.filter { it.session === session }.toList()) {
            failPath(state, NearbyProtocol.REASON_NETWORK_UNAVAILABLE, unregister = true)
        }
        maybeCloseOrphanSessions()
    }

    private fun maybeCloseOrphanSessions() {
        for (retired in retiredSessions.keys.toList()) {
            if (!sessionInUse(retired)) {
                retiredSessions.remove(retired)
                sessionPeers.remove(retired)
                closeSessionQuietly(retired)
            }
        }
        if (!wantPublish && publishSession != null && !sessionInUse(publishSession)) {
            closePublishSessionInternal(emitLost = false)
        }
        if (!wantSubscribe && subscribeSession != null && !sessionInUse(subscribeSession)) {
            closeSubscribeSessionInternal(emitLost = false)
        }
        if (!wantPublish && !wantSubscribe && !attaching && transports.isEmpty() && paths.isEmpty() &&
            pendingOpens.isEmpty()
        ) {
            val session = attachedSession
            attachedSession = null
            if (session != null) {
                try {
                    session.close()
                } catch (_: Throwable) {
                }
            }
        }
    }

    // ---------------------------------------------------------------------
    // Data path (Wi-Fi Aware network request)
    // ---------------------------------------------------------------------

    private fun isPathActive(state: AwarePathState): Boolean =
        !state.closed && paths[state.pathHandle] === state

    @TargetApi(29)
    private fun evaluatePath(state: AwarePathState) {
        if (!isPathActive(state) || state.ready) return
        val network = state.network ?: return
        val linkProperties = state.linkProperties ?: return
        val info = state.info as? WifiAwareNetworkInfo ?: return
        val interfaceName = linkProperties.interfaceName ?: return
        val localInet = NearbyNet.pickIpv6Address(linkProperties) ?: return
        val localAddress = NearbyNet.formatLocalHost(localInet, interfaceName) ?: run {
            failPath(state, NearbyProtocol.REASON_LINK_FAILED, unregister = true)
            return
        }
        val peerHost = NearbyNet.formatPeerHost(info.peerIpv6Addr, interfaceName, localInet) ?: run {
            failPath(state, NearbyProtocol.REASON_LINK_FAILED, unregister = true)
            return
        }
        state.ready = true
        state.timeout?.let { mainHandler.removeCallbacks(it) }
        state.timeout = null
        val peerPort = info.port.takeIf { it in 1..65535 }
        events.emitLinkReady(
            pathHandle = state.pathHandle,
            kind = NearbyProtocol.KIND_AWARE,
            host = peerHost,
            port = peerPort,
            localAddress = localAddress,
            interfaceName = interfaceName,
            networkRef = NearbyNet.networkRef(network),
        )
    }

    private fun failPath(state: AwarePathState, reason: String, unregister: Boolean) {
        if (state.closed) return
        state.closed = true
        if (paths[state.pathHandle] === state) paths.remove(state.pathHandle)
        state.timeout?.let { mainHandler.removeCallbacks(it) }
        state.timeout = null
        val callback = state.callback
        state.callback = null
        if (callback != null && unregister) {
            try {
                connectivityManager?.unregisterNetworkCallback(callback)
            } catch (_: Throwable) {
            }
        }
        if (state.tempSessionOwned) closeSessionQuietly(state.session)
        events.emitLinkFailed(state.pathHandle, NearbyProtocol.KIND_AWARE, reason)
        maybeCloseOrphanSessions()
    }

    private fun failPathsForKind(kind: Int, reason: String) {
        for (state in paths.values.filter { it.kind == kind }.toList()) {
            failPath(state, reason, unregister = true)
        }
    }

    private fun closeTransportsForSession(
        session: DiscoverySession?,
        reason: String,
        updateOrphans: Boolean,
    ) {
        if (session == null) return
        for (transport in transports.values.filter { it.session === session }.toList()) {
            closeAwareTransport(transport, reason, updateOrphans)
        }
    }

    private fun failPathsForSession(session: DiscoverySession?, reason: String) {
        if (session == null) return
        for (state in paths.values.filter { it.session === session }.toList()) {
            failPath(state, reason, unregister = true)
        }
    }

    private fun failAllPaths(reason: String) {
        for (state in paths.values.toList()) {
            failPath(state, reason, unregister = true)
        }
    }
}
