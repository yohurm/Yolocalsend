package org.localsend.localsend_app.nearby

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.ParcelUuid
import android.os.SystemClock
import java.util.ArrayDeque
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap

/** Result of an immediate control transport attempt (before asynchronous controlOpened). */
data class TransportConnectResult(
    val transportId: String? = null,
    val reason: String? = null,
    val detail: String? = null,
)

/**
 * BLE adapter:
 *  - connectable advertiser carrying only the project service UUID (descriptor
 *    lives in the GATT descriptor characteristic, never in the advert);
 *  - service filtered scanner that, for each new peer, connects once to read
 *    the 20 byte descriptor characteristic and then emits a BLE observation;
 *  - GATT server (descriptor read / control write with response / control
 *    indicate) and GATT client (descriptor read / indication subscribe /
 *    control write with response), fragmented by the negotiated MTU-3 and
 *    serialized one operation at a time.
 *
 * All mutable state is confined to the main looper; stack callbacks post there
 * and carry a generation token so late callbacks from old scans/connections
 * cannot touch newer state.
 */
@SuppressLint("MissingPermission")
class NearbyBle(
    private val context: Context,
    private val mainHandler: Handler,
    private val events: NearbyEventDispatcher,
    private val capabilities: NearbyCapabilities,
    private val ids: NearbyIds,
) {
    companion object {
        private const val MAX_SCANNED_PEERS = 48
        private const val PROBE_TIMEOUT_MS = 4_000L
        private const val PROBE_RETRY_BACKOFF_MS = 20_000L
        private const val MAX_PROBE_QUEUE = 16
    private const val CLIENT_TIMEOUT_MS = 20_000L
    // A single GATT write/indication must complete (callback) within this
    // budget; otherwise the stack has lost a completion and the transport is
    // torn down so TLS/control does not stall forever in "in flight".
    private const val GATT_OP_TIMEOUT_MS = 8_000L
        private const val MAX_SERVER_CONNECTIONS = 8
        private const val MAX_SERVER_TRANSPORTS = 8
        private const val MAX_CLIENT_TRANSPORTS = 4
        private const val MAX_OUTGOING_BYTES = 256 * 1024
        private const val SCAN_POST_INTERVAL_MS = 400L
        private const val OBSERVATION_INTERVAL_MS = 1_000L
        private const val DEFAULT_MTU = 23
        private const val SERVICE_ADDED_TIMEOUT_MS = 2_000L
        private const val REQUESTED_MTU = 517
        // Android's BluetoothGattCharacteristic value buffer is capped at 512
        // bytes (GATT_MAX_ATTR_LEN). Asking MTU 517 gives 514 bytes on the ATT
        // layer, but older peers (Android 12/EMUI observed) deliver only the
        // first 512 bytes and silently drop the tail, corrupting the TLS stream.
        private const val MAX_GATT_VALUE_BYTES = 512
    }

    // ---------------------------------------------------------------------
    // Shared helpers / types
    // ---------------------------------------------------------------------

    private class OutgoingBuffer(private val maxBytes: Int) {
        private val chunks = ArrayDeque<ByteArray>()
        private var headOffset = 0
        private var total = 0

        val pending: Int get() = total

        fun append(data: ByteArray): Boolean {
            if (data.isEmpty()) return true
            if (total + data.size > maxBytes) return false
            chunks.addLast(data.copyOf())
            total += data.size
            return true
        }

        fun take(max: Int): ByteArray? {
            if (total <= 0 || max <= 0) return null
            val first = chunks.peekFirst() ?: return null
            val remaining = first.size - headOffset
            val n = minOf(max, remaining, total)
            val out = first.copyOfRange(headOffset, headOffset + n)
            headOffset += n
            total -= n
            if (headOffset >= first.size) {
                chunks.removeFirst()
                headOffset = 0
            }
            return out
        }

        fun clear() {
            chunks.clear()
            headOffset = 0
            total = 0
        }
    }

    private data class ScannedPeer(
        val address: String,
        var deviceName: String? = null,
        var rssi: Int? = null,
        var lastSeen: Long = 0L,
        var descriptor: ByteArray? = null,
        var probeQueued: Boolean = false,
        var lastObserved: Long = 0L,
    )

    private class ServerPeer(val address: String, val device: BluetoothDevice) {
        var mtu: Int = DEFAULT_MTU
        var subscribed: Boolean = false
        var transport: ServerTransport? = null
        // FIFO of transports that issued a successful notifyCharacteristicChanged and
        // whose onNotificationSent callback is still outstanding. Android's callback
        // only carries the device address, so this token queue isolates late acks of
        // a retired transport from the current one for the same address.
        val pendingIndications = ArrayDeque<ServerTransport>()
    }

    private inner class ServerTransport(
        val transportId: String,
        val address: String,
        val device: BluetoothDevice,
    ) {
        val out = OutgoingBuffer(MAX_OUTGOING_BYTES)
        var mtu: Int = DEFAULT_MTU
        var inFlight: Boolean = false
        var opTimeout: Runnable? = null
        var closed: Boolean = false
    }

    private enum class ClientState { CONNECTING, DISCOVERING, READING_DESCRIPTOR, ENABLING, OPEN, CLOSED }

    private class ClientTransport(
        val transportId: String,
        val address: String,
        val expectedDescriptor: ByteArray?,
    ) {
        val out = OutgoingBuffer(MAX_OUTGOING_BYTES)
        var gatt: BluetoothGatt? = null
        var state: ClientState = ClientState.CONNECTING
        var mtu: Int = DEFAULT_MTU
        var mtuPending: Boolean = false
        var mtuTimeout: Runnable? = null
        var writeInFlight: Boolean = false
        var opTimeout: Runnable? = null
        var closed: Boolean = false
        var reason: String? = null
        var upChar: BluetoothGattCharacteristic? = null
        var downChar: BluetoothGattCharacteristic? = null
        var cccd: BluetoothGattDescriptor? = null
        var timeout: Runnable? = null
    }

    // ---------------------------------------------------------------------
    // State
    // ---------------------------------------------------------------------

    // Advertising + GATT server
    @Volatile
    private var advertiseGen = 0L
    private var advertising = false
    private var advertiseDescriptor: ByteArray? = null
    private var advertiseCallback: AdvertiseCallback? = null
    private var advertiseFailureListener: ((String) -> Unit)? = null
    private var pendingAdvertiseStart = false
    private var pendingAdvertiseGeneration = 0L
    private var serviceAddedTimeout: Runnable? = null
    private var gattServer: BluetoothGattServer? = null
    private var gattServiceReady: Boolean = false
    private var serverDraining = false
    private var downChar: BluetoothGattCharacteristic? = null
    private var upChar: BluetoothGattCharacteristic? = null
    private var descriptorChar: BluetoothGattCharacteristic? = null
    private val serverConnections = LinkedHashMap<String, ServerPeer>()
    private val serverTransports = LinkedHashMap<String, ServerTransport>()

    // Scanning + descriptor probes
    @Volatile
    private var scanGen = 0L
    @Volatile
    private var scanning = false
    @Volatile
    private var dartScanGeneration: Int = 0
    private var scanCallback: ScanCallback? = null
    private var scanFailureListener: ((String) -> Unit)? = null
    private val scanned = LinkedHashMap<String, ScannedPeer>()
    private val emittedScanHandles = LinkedHashSet<String>()
    private val probeQueue = ArrayDeque<String>()
    private var activeProbe: DescriptorProbe? = null
    private val probeFailedUntil = HashMap<String, Long>()
    private val scanPostTimes = ConcurrentHashMap<String, Long>()
    private val knownDescriptors = HashMap<String, ByteArray>()

    // GATT client transports
    private val clientTransports = LinkedHashMap<String, ClientTransport>()

    // ---------------------------------------------------------------------
    // Public API (main thread)
    // ---------------------------------------------------------------------

    fun startAdvertising(descriptor: ByteArray, onFailed: ((String) -> Unit)? = null): Boolean {
        val capability = capabilities.check(NearbyProtocol.KEY_BLE_ADVERTISE)
        if (!capability.available) {
            events.emitError("ble", capability.reason ?: NearbyProtocol.REASON_UNSUPPORTED, "BLE advertising unavailable")
            return false
        }
        if (NearbyProtocol.parseDescriptor(descriptor) == null) {
            events.emitError("ble", NearbyProtocol.REASON_PROTOCOL_ERROR, "Invalid BLE descriptor")
            return false
        }
        val manager = bluetoothManager()
        val adapter = manager?.adapter
        if (manager == null || adapter == null) {
            events.emitError("ble", NearbyProtocol.REASON_UNSUPPORTED, "Bluetooth unavailable")
            return false
        }

        // Rotation must keep the GATT server and every active subscribed control stream alive:
        // only stop the advertiser, update the descriptor new connections will read, and
        // (re)start advertising. A bound file session is never torn down by a rid rotation.
        stopAdvertiserOnly()
        advertiseFailureListener = onFailed
        advertiseDescriptor = descriptor.copyOf()
        // A server kept alive after stopAdvertising may still serve active connections.
        if (gattServer != null && gattServiceReady) {
            serverDraining = false
            val existingDescriptor = descriptorChar
            if (existingDescriptor != null) {
                try {
                    @Suppress("DEPRECATION")
                    existingDescriptor.value = descriptor.copyOf()
                } catch (_: Throwable) {
                }
            }
            pendingAdvertiseStart = true
            pendingAdvertiseGeneration = ++advertiseGen
            startAdvertisingNow(pendingAdvertiseGeneration)
            return true
        }
        if (gattServer != null && !gattServiceReady) {
            // Service registration is still in flight: reuse it and advertise the latest descriptor.
            serverDraining = false
            pendingAdvertiseStart = true
            pendingAdvertiseGeneration = ++advertiseGen
            val generation = pendingAdvertiseGeneration
            serviceAddedTimeout?.let { mainHandler.removeCallbacks(it) }
            serviceAddedTimeout = null
            val timeout = Runnable {
                if (pendingAdvertiseStart && pendingAdvertiseGeneration == generation) {
                    failAdvertisingStart(NearbyProtocol.REASON_TIMEOUT, "GATT service registration timed out")
                }
            }
            serviceAddedTimeout = timeout
            mainHandler.postDelayed(timeout, SERVICE_ADDED_TIMEOUT_MS)
            return true
        }

        val server = try {
            manager.openGattServer(context, gattServerCallback)
        } catch (t: Throwable) {
            advertiseFailureListener = null
            events.emitError(
                "ble",
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_BUSY,
                "Unable to open GATT server",
            )
            return false
        }
        if (server == null) {
            advertiseFailureListener = null
            events.emitError("ble", NearbyProtocol.REASON_BUSY, "GATT server unavailable")
            return false
        }
        val service = buildGattService(descriptor)
        if (service == null) {
            advertiseFailureListener = null
            try {
                server.close()
            } catch (_: Throwable) {
            }
            events.emitError("ble", NearbyProtocol.REASON_UNSUPPORTED, "Unable to build GATT service")
            return false
        }
        val added = try {
            server.addService(service)
        } catch (t: Throwable) {
            advertiseFailureListener = null
            try {
                server.close()
            } catch (_: Throwable) {
            }
            events.emitError(
                "ble",
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_BUSY,
                "Unable to register GATT service",
            )
            return false
        }
        if (!added) {
            advertiseFailureListener = null
            try {
                server.close()
            } catch (_: Throwable) {
            }
            events.emitError("ble", NearbyProtocol.REASON_BUSY, "Unable to register GATT service")
            return false
        }
        gattServer = server
        gattServiceReady = false
        downChar = service.getCharacteristic(NearbyProtocol.GATT_CONTROL_DOWN_UUID)
        upChar = service.getCharacteristic(NearbyProtocol.GATT_CONTROL_UP_UUID)
        descriptorChar = service.getCharacteristic(NearbyProtocol.GATT_DESCRIPTOR_UUID)
        serverDraining = false
        pendingAdvertiseStart = true
        pendingAdvertiseGeneration = ++advertiseGen
        val generation = pendingAdvertiseGeneration
        val timeout = Runnable {
            if (pendingAdvertiseStart && pendingAdvertiseGeneration == generation) {
                failAdvertisingStart(NearbyProtocol.REASON_TIMEOUT, "GATT service registration timed out")
            }
        }
        serviceAddedTimeout = timeout
        mainHandler.postDelayed(timeout, SERVICE_ADDED_TIMEOUT_MS)
        return true
    }

    fun stopAdvertising() {
        stopAdvertisingInternal(forceCloseTransports = false)
    }

    fun startScan(generation: Int = 0, onFailed: ((String) -> Unit)? = null): Boolean {
        stopScanInternal(emitLost = true)
        scanFailureListener = onFailed
        val capability = capabilities.check(NearbyProtocol.KEY_BLE_SCAN)
        if (!capability.available) {
            scanFailureListener = null
            events.emitError("ble", capability.reason ?: NearbyProtocol.REASON_UNSUPPORTED, "BLE scan unavailable")
            return false
        }
        val adapter = bluetoothAdapter()
        val scanner = try {
            adapter?.bluetoothLeScanner
        } catch (t: Throwable) {
            null
        }
        if (scanner == null) {
            scanFailureListener = null
            events.emitError("ble", NearbyProtocol.REASON_UNSUPPORTED, "BLE scanner unavailable")
            return false
        }
        scanGen += 1
        dartScanGeneration = generation
        val nativeGeneration = scanGen
        scanning = true
        val callback = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, result: ScanResult?) {
                handleRawScanResult(nativeGeneration, result)
            }

            override fun onBatchScanResults(results: MutableList<ScanResult>?) {
                results?.forEach { handleRawScanResult(nativeGeneration, it) }
            }

            override fun onScanFailed(errorCode: Int) {
                mainHandler.post {
                    if (!scanning || scanGen != nativeGeneration) return@post
                    val listener = scanFailureListener
                    val reason = mapScanFailure(errorCode)
                    stopScanInternal(emitLost = true)
                    events.emitError("ble", reason, "BLE scan failed ($errorCode)")
                    events.emitCapabilitiesChanged()
                    listener?.invoke(reason)
                }
            }
        }
        scanCallback = callback
        val filters = listOf(
            ScanFilter.Builder()
                .setServiceUuid(ParcelUuid(NearbyProtocol.BLE_SERVICE_UUID))
                .build()
        )
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
            .setCallbackType(ScanSettings.CALLBACK_TYPE_ALL_MATCHES)
            .setReportDelay(0L)
            .build()
        return try {
            scanner.startScan(filters, settings, callback)
            true
        } catch (t: Throwable) {
            scanFailureListener = null
            scanning = false
            scanCallback = null
            events.emitError(
                "ble",
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_BUSY,
                "Unable to start BLE scan",
            )
            false
        }
    }

    fun stopScan() {
        stopScanInternal(emitLost = true)
    }

    fun connectGattClient(sourceHandle: String?): TransportConnectResult {
        val raw = sourceHandle?.trim()
        if (raw.isNullOrEmpty() || !NearbyProtocol.isValidMacAddress(raw)) {
            return TransportConnectResult(reason = NearbyProtocol.REASON_PROTOCOL_ERROR, detail = "Invalid BLE handle")
        }
        val address = NearbyProtocol.normalizeMacAddress(raw)
        val capability = capabilities.check(NearbyProtocol.KEY_GATT_CLIENT)
        if (!capability.available) {
            return TransportConnectResult(
                reason = capability.reason ?: NearbyProtocol.REASON_UNSUPPORTED,
                detail = "GATT client unavailable",
            )
        }
        if (clientTransports.size >= MAX_CLIENT_TRANSPORTS ||
            clientTransports.values.any { !it.closed && it.address == address }
        ) {
            return TransportConnectResult(reason = NearbyProtocol.REASON_BUSY, detail = "Too many GATT connections")
        }
        val adapter = bluetoothAdapter()
            ?: return TransportConnectResult(reason = NearbyProtocol.REASON_UNSUPPORTED, detail = "Bluetooth unavailable")
        val device = try {
            adapter.getRemoteDevice(address)
        } catch (_: Throwable) {
            return TransportConnectResult(reason = NearbyProtocol.REASON_PROTOCOL_ERROR, detail = "Unknown BLE device")
        }
        val transport = ClientTransport(
            transportId = ids.next("ble-gatt"),
            address = address,
            expectedDescriptor = knownDescriptors[address]?.copyOf(),
        )
        clientTransports[transport.transportId] = transport
        val timeout = Runnable { closeClientTransport(transport, NearbyProtocol.REASON_TIMEOUT) }
        transport.timeout = timeout
        mainHandler.postDelayed(timeout, CLIENT_TIMEOUT_MS)
        val gatt = try {
            device.connectGatt(context, false, clientCallback(transport), BluetoothDevice.TRANSPORT_LE)
        } catch (t: Throwable) {
            closeClientTransport(
                transport,
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_BUSY,
                emitClosed = false,
            )
            return TransportConnectResult(reason = transport.reason ?: NearbyProtocol.REASON_BUSY, detail = "connectGatt failed")
        }
        if (gatt == null) {
            closeClientTransport(transport, NearbyProtocol.REASON_BUSY, emitClosed = false)
            return TransportConnectResult(reason = NearbyProtocol.REASON_BUSY, detail = "connectGatt failed")
        }
        transport.gatt = gatt
        return TransportConnectResult(transportId = transport.transportId)
    }

    fun hasTransport(transportId: String): Boolean =
        clientTransports.containsKey(transportId) || serverTransports.containsKey(transportId)

    /** Returns null when the transport is unknown to BLE. */
    fun writeControl(transportId: String, data: ByteArray): Boolean? {
        val client = clientTransports[transportId]
        if (client != null) {
            if (client.closed) return false
            if (data.size > MAX_OUTGOING_BYTES || !client.out.append(data)) {
                closeClientTransport(client, NearbyProtocol.REASON_PROTOCOL_ERROR)
                return false
            }
            pumpClient(client)
            return true
        }
        val server = serverTransports[transportId]
        if (server != null) {
            if (server.closed) return false
            if (data.size > MAX_OUTGOING_BYTES || !server.out.append(data)) {
                closeServerTransport(server, NearbyProtocol.REASON_PROTOCOL_ERROR)
                return false
            }
            pumpServer(server)
            return true
        }
        return null
    }

    fun closeControl(transportId: String): Boolean {
        val client = clientTransports[transportId]
        if (client != null) {
            closeClientTransport(client, NearbyProtocol.REASON_CANCELLED)
            return true
        }
        val server = serverTransports[transportId]
        if (server != null) {
            val device = server.device
            closeServerTransport(server, NearbyProtocol.REASON_CANCELLED)
            try {
                gattServer?.cancelConnection(device)
            } catch (_: Throwable) {
            }
            return true
        }
        return false
    }

    fun dispose() {
        stopAdvertisingInternal(forceCloseTransports = true)
        stopScanInternal(emitLost = false)
        closeAllClientTransports(NearbyProtocol.REASON_CANCELLED)
        knownDescriptors.clear()
    }

    // ---------------------------------------------------------------------
    // GATT server
    // ---------------------------------------------------------------------

    private fun buildGattService(descriptor: ByteArray): BluetoothGattService? {
        return try {
            val service = BluetoothGattService(
                NearbyProtocol.BLE_SERVICE_UUID,
                BluetoothGattService.SERVICE_TYPE_PRIMARY,
            )
            val descriptorCharacteristic = BluetoothGattCharacteristic(
                NearbyProtocol.GATT_DESCRIPTOR_UUID,
                BluetoothGattCharacteristic.PROPERTY_READ,
                BluetoothGattCharacteristic.PERMISSION_READ,
            )
            @Suppress("DEPRECATION")
            descriptorCharacteristic.value = descriptor.copyOf()
            val controlUp = BluetoothGattCharacteristic(
                NearbyProtocol.GATT_CONTROL_UP_UUID,
                BluetoothGattCharacteristic.PROPERTY_WRITE,
                BluetoothGattCharacteristic.PERMISSION_WRITE,
            )
            val controlDown = BluetoothGattCharacteristic(
                NearbyProtocol.GATT_CONTROL_DOWN_UUID,
                BluetoothGattCharacteristic.PROPERTY_INDICATE,
                BluetoothGattCharacteristic.PERMISSION_READ,
            )
            val cccd = BluetoothGattDescriptor(
                NearbyProtocol.CCCD_UUID,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
            )
            controlDown.addDescriptor(cccd)
            if (!service.addCharacteristic(descriptorCharacteristic)) return null
            if (!service.addCharacteristic(controlUp)) return null
            if (!service.addCharacteristic(controlDown)) return null
            service
        } catch (_: Throwable) {
            null
        }
    }

    private val gattServerCallback = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService?) {
            mainHandler.post {
                if (service == null || service.uuid != NearbyProtocol.BLE_SERVICE_UUID) return@post
                if (!pendingAdvertiseStart || gattServer == null) return@post
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    gattServiceReady = true
                    startAdvertisingNow(pendingAdvertiseGeneration)
                } else {
                    failAdvertisingStart(NearbyProtocol.REASON_BUSY, "GATT service registration failed")
                }
            }
        }

        override fun onConnectionStateChange(device: BluetoothDevice?, status: Int, newState: Int) {
            mainHandler.post {
                val server = gattServer ?: return@post
                val dev = device ?: return@post
                val address = safeAddress(dev) ?: return@post
                if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                    val existing = serverConnections[address]
                    if (existing == null && (serverConnections.size >= MAX_SERVER_CONNECTIONS || serverDraining)) {
                        try {
                            server.cancelConnection(dev)
                        } catch (_: Throwable) {
                        }
                        return@post
                    }
                    if (existing == null) serverConnections[address] = ServerPeer(address, dev)
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                    val peer = serverConnections.remove(address) ?: return@post
                    peer.transport?.let { closeServerTransport(it, "disconnected") }
                    maybeCloseIdleGattServer()
                }
            }
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice?,
            requestId: Int,
            offset: Int,
            characteristic: BluetoothGattCharacteristic?,
        ) {
            mainHandler.post {
                val server = gattServer ?: return@post
                if (device == null || characteristic == null) return@post
                if (characteristic.uuid != NearbyProtocol.GATT_DESCRIPTOR_UUID) {
                    sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, 0, null)
                    return@post
                }
                val descriptor = advertiseDescriptor
                if (descriptor == null) {
                    sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_READ_NOT_PERMITTED, 0, null)
                } else if (offset != 0) {
                    sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, 0, null)
                } else {
                    sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_SUCCESS, 0, descriptor.copyOf())
                }
            }
        }

        override fun onDescriptorWriteRequest(
            device: BluetoothDevice?,
            requestId: Int,
            descriptor: BluetoothGattDescriptor?,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?,
        ) {
            val rawValue = value?.copyOf()
            mainHandler.post {
                val server = gattServer ?: return@post
                if (device == null || descriptor == null) return@post
                val address = safeAddress(device) ?: return@post
                val isControlCccd = descriptor.uuid == NearbyProtocol.CCCD_UUID &&
                    (descriptor.characteristic == null ||
                        descriptor.characteristic?.uuid == NearbyProtocol.GATT_CONTROL_DOWN_UUID)
                if (!isControlCccd || preparedWrite || offset != 0 || rawValue == null || rawValue.size < 2) {
                    if (responseNeeded) {
                        sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, 0, null)
                    }
                    return@post
                }
                val enabled = (rawValue[0].toInt() and 0xFF) != 0
                val peer = serverConnections[address] ?: ServerPeer(address, device).also { serverConnections[address] = it }
                if (enabled) {
                    if (peer.transport == null) {
                        if (serverTransports.size >= MAX_SERVER_TRANSPORTS) {
                            if (responseNeeded) {
                                sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_FAILURE, 0, null)
                            }
                            return@post
                        }
                        val transport = ServerTransport(ids.next("ble-gatt"), address, device)
                        transport.mtu = peer.mtu
                        peer.transport = transport
                        peer.subscribed = true
                        serverTransports[transport.transportId] = transport
                        if (responseNeeded) {
                            sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
                        }
                        // The remote central opened this GATT connection; this side is the TLS server.
                        events.emitControlOpened(transport.transportId, tlsClient = false)
                    } else {
                        peer.subscribed = true
                        if (responseNeeded) {
                            sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
                        }
                    }
                } else {
                    if (responseNeeded) {
                        sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
                    }
                    peer.subscribed = false
                    peer.transport?.let { closeServerTransport(it, NearbyProtocol.REASON_CANCELLED) }
                }
            }
        }

        override fun onDescriptorReadRequest(
            device: BluetoothDevice?,
            requestId: Int,
            offset: Int,
            descriptor: BluetoothGattDescriptor?,
        ) {
            mainHandler.post {
                val server = gattServer ?: return@post
                if (device == null) return@post
                sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, 0, null)
            }
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice?,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic?,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?,
        ) {
            val data = value?.copyOf()
            mainHandler.post {
                val server = gattServer ?: return@post
                if (device == null || characteristic == null) return@post
                if (characteristic.uuid != NearbyProtocol.GATT_CONTROL_UP_UUID) {
                    if (responseNeeded) {
                        sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, 0, null)
                    }
                    return@post
                }
                val address = safeAddress(device)
                val peer = if (address != null) serverConnections[address] else null
                val transport = peer?.transport
                if (peer == null || !peer.subscribed || transport == null || transport.closed ||
                    preparedWrite || offset != 0 || data == null
                ) {
                    if (responseNeeded) {
                        sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_FAILURE, 0, null)
                    }
                    return@post
                }
                if (responseNeeded) {
                    sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
                }
                if (data.isNotEmpty()) {
                    events.emitControlBytes(transport.transportId, data)
                }
            }
        }

        override fun onExecuteWrite(device: BluetoothDevice?, requestId: Int, execute: Boolean) {
            mainHandler.post {
                val server = gattServer ?: return@post
                if (device != null) {
                    sendResponseSafe(server, device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, 0, null)
                }
            }
        }

        override fun onMtuChanged(device: BluetoothDevice?, mtu: Int) {
            mainHandler.post {
                val address = safeAddress(device) ?: return@post
                val peer = serverConnections[address] ?: return@post
                val effective = maxOf(DEFAULT_MTU, mtu)
                peer.mtu = effective
                peer.transport?.let {
                    it.mtu = effective
                    pumpServer(it)
                }
            }
        }

        override fun onNotificationSent(device: BluetoothDevice?, status: Int) {
            mainHandler.post {
                val address = safeAddress(device) ?: return@post
                val peer = serverConnections[address] ?: return@post
                // Only the transport that actually issued the oldest outstanding
                // indication may consume this ack. A late ack from a retired
                // transport is discarded without touching the current transport's
                // inFlight flag or watchdog.
                val transport = peer.pendingIndications.pollFirst() ?: return@post
                if (transport.closed || peer.transport !== transport) return@post
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    closeServerTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
                    return@post
                }
                transport.opTimeout?.let { mainHandler.removeCallbacks(it) }
                transport.opTimeout = null
                transport.inFlight = false
                pumpServer(transport)
            }
        }
    }

    private fun startAdvertisingNow(generation: Long) {
        if (generation != advertiseGen || !pendingAdvertiseStart) return
        pendingAdvertiseStart = false
        serviceAddedTimeout?.let { mainHandler.removeCallbacks(it) }
        serviceAddedTimeout = null
        val adapter = bluetoothAdapter()
        val advertiser = try {
            adapter?.bluetoothLeAdvertiser
        } catch (_: Throwable) {
            null
        }
        if (advertiser == null) {
            failAdvertisingStart(NearbyProtocol.REASON_UNSUPPORTED, "BLE advertiser unavailable")
            return
        }
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
            .setConnectable(true)
            .setTimeout(0)
            .build()
        // Only the service UUID is advertised. The 20 byte descriptor is served
        // from the GATT descriptor characteristic, never from the advert payload.
        val data = AdvertiseData.Builder()
            .addServiceUuid(ParcelUuid(NearbyProtocol.BLE_SERVICE_UUID))
            .setIncludeDeviceName(false)
            .setIncludeTxPowerLevel(false)
            .build()
        val callback = object : AdvertiseCallback() {
            override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
                mainHandler.post {
                    if (generation != advertiseGen) {
                        try {
                            advertiser.stopAdvertising(this)
                        } catch (_: Throwable) {
                        }
                        return@post
                    }
                    advertising = true
                }
            }

            override fun onStartFailure(errorCode: Int) {
                mainHandler.post {
                    if (generation != advertiseGen) return@post
                    advertising = false
                    val reason = when (errorCode) {
                        AdvertiseCallback.ADVERTISE_FAILED_TOO_MANY_ADVERTISERS,
                        AdvertiseCallback.ADVERTISE_FAILED_ALREADY_STARTED
                        -> NearbyProtocol.REASON_BUSY
                        AdvertiseCallback.ADVERTISE_FAILED_DATA_TOO_LARGE -> NearbyProtocol.REASON_PROTOCOL_ERROR
                        AdvertiseCallback.ADVERTISE_FAILED_FEATURE_UNSUPPORTED -> NearbyProtocol.REASON_UNSUPPORTED
                        else -> NearbyProtocol.REASON_LINK_FAILED
                    }
                    failAdvertisingStart(reason, "BLE advertising failed ($errorCode)")
                }
            }
        }
        advertiseCallback = callback
        try {
            advertiser.startAdvertising(settings, data, callback)
        } catch (t: Throwable) {
            advertiseCallback = null
            failAdvertisingStart(
                if (t is SecurityException) NearbyProtocol.REASON_PERMISSION_DENIED else NearbyProtocol.REASON_BUSY,
                "Unable to start BLE advertising",
            )
        }
    }

    private fun failAdvertisingStart(reason: String, message: String) {
        val listener = advertiseFailureListener
        advertiseFailureListener = null
        advertiseGen += 1
        pendingAdvertiseStart = false
        serviceAddedTimeout?.let { mainHandler.removeCallbacks(it) }
        serviceAddedTimeout = null
        advertiseCallback = null
        advertising = false
        advertiseDescriptor = null
        // Do not tear down an active GATT control session just because a new advertisement
        // failed. Only an idle server (no subscribed transports/connections) is released.
        if (gattServer != null && (serverTransports.isNotEmpty() || serverConnections.isNotEmpty())) {
            serverDraining = true
        }
        maybeCloseIdleGattServer()
        events.emitError("ble", reason, message)
        events.emitCapabilitiesChanged()
        listener?.invoke(reason)
    }

    /** Stops only the BLE advertiser; the GATT server and active streams stay untouched. */
    private fun stopAdvertiserOnly() {
        advertiseFailureListener = null
        advertiseGen += 1
        pendingAdvertiseStart = false
        serviceAddedTimeout?.let { mainHandler.removeCallbacks(it) }
        serviceAddedTimeout = null
        val callback = advertiseCallback
        advertiseCallback = null
        if (callback != null) {
            try {
                bluetoothAdapter()?.bluetoothLeAdvertiser?.stopAdvertising(callback)
            } catch (_: Throwable) {
            }
        }
        advertising = false
    }

    private fun stopAdvertisingInternal(forceCloseTransports: Boolean) {
        stopAdvertiserOnly()
        advertiseDescriptor = null
        if (forceCloseTransports) {
            serverDraining = false
            closeAllServerTransports(NearbyProtocol.REASON_CANCELLED)
            closeGattServerNow()
            return
        }
        if (serverTransports.isEmpty() && serverConnections.isEmpty()) {
            serverDraining = false
            closeGattServerNow()
        } else {
            // Keep the GATT server and every active subscribed control stream alive.
            // Reject only new connections while no advertisement is running.
            serverDraining = true
        }
    }

    private fun maybeCloseIdleGattServer() {
        if (gattServer == null) return
        if (advertising || pendingAdvertiseStart) return
        if (serverTransports.isNotEmpty() || serverConnections.isNotEmpty()) return
        serverDraining = false
        closeGattServerNow()
    }

    private fun closeGattServerNow() {
        val server = gattServer
        gattServer = null
        gattServiceReady = false
        if (server != null) {
            for (peer in serverConnections.values.toList()) {
                try {
                    server.cancelConnection(peer.device)
                } catch (_: Throwable) {
                }
            }
            try {
                server.close()
            } catch (_: Throwable) {
            }
        }
        serverConnections.clear()
        downChar = null
        upChar = null
        descriptorChar = null
        serverDraining = false
    }

    private fun closeAllServerTransports(reason: String) {
        for (transport in serverTransports.values.toList()) {
            closeServerTransport(transport, reason)
        }
    }

    private fun closeServerTransport(transport: ServerTransport, reason: String) {
        if (transport.closed) return
        transport.closed = true
        transport.opTimeout?.let { mainHandler.removeCallbacks(it) }
        transport.opTimeout = null
        transport.out.clear()
        serverTransports.remove(transport.transportId)
        val peer = serverConnections[transport.address]
        if (transport.inFlight) {
            // A watchdog timeout means the stack already lost the callback; drop the
            // token so it cannot consume the next transport's ack. For any other close
            // keep the token so a late callback is matched to this retired transport
            // and discarded instead of clearing the next transport's inFlight state.
            if (reason == NearbyProtocol.REASON_TIMEOUT) {
                peer?.pendingIndications?.removeAll { it === transport }
            }
            transport.inFlight = false
        }
        if (peer?.transport === transport) {
            peer.transport = null
            peer.subscribed = false
        }
        events.emitControlClosed(transport.transportId, reason)
        maybeCloseIdleGattServer()
    }

    private fun pumpServer(transport: ServerTransport) {
        if (transport.closed || transport.inFlight) return
        if (transport.out.pending <= 0) return
        val server = gattServer ?: return
        val characteristic = downChar ?: return
        val chunk = transport.out.take(minOf(maxOf(1, transport.mtu - 3), MAX_GATT_VALUE_BYTES)) ?: return
        val peer = serverConnections[transport.address]
        transport.inFlight = true
        transport.opTimeout?.let { mainHandler.removeCallbacks(it) }
        val watchdog = Runnable {
            if (!transport.closed && transport.inFlight) {
                closeServerTransport(transport, NearbyProtocol.REASON_TIMEOUT)
            }
        }
        transport.opTimeout = watchdog
        mainHandler.postDelayed(watchdog, GATT_OP_TIMEOUT_MS)
        val sent = try {
            if (Build.VERSION.SDK_INT >= 33) {
                server.notifyCharacteristicChanged(transport.device, characteristic, true, chunk) == 0
            } else {
                @Suppress("DEPRECATION")
                characteristic.value = chunk
                @Suppress("DEPRECATION")
                server.notifyCharacteristicChanged(transport.device, characteristic, true)
            }
        } catch (_: Throwable) {
            false
        }
        if (!sent) {
            transport.inFlight = false
            closeServerTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
        } else {
            peer?.pendingIndications?.addLast(transport)
        }
    }

    // ---------------------------------------------------------------------
    // GATT client
    // ---------------------------------------------------------------------

    private fun clientCallback(transport: ClientTransport): BluetoothGattCallback {
        return object : BluetoothGattCallback() {
            private fun active(gatt: BluetoothGatt): Boolean = !transport.closed && transport.gatt === gatt

            override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
                mainHandler.post {
                    if (!active(gatt)) return@post
                    if (status == BluetoothGatt.GATT_SUCCESS && newState == BluetoothProfile.STATE_CONNECTED) {
                        if (transport.state != ClientState.CONNECTING) return@post
                        transport.state = ClientState.DISCOVERING
                        val started = try {
                            gatt.discoverServices()
                        } catch (_: Throwable) {
                            false
                        }
                        if (!started) closeClientTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
                    } else if (newState == BluetoothProfile.STATE_DISCONNECTED || status != BluetoothGatt.GATT_SUCCESS) {
                        val reason = if (transport.state == ClientState.OPEN) {
                            "disconnected"
                        } else {
                            NearbyProtocol.REASON_LINK_FAILED
                        }
                        closeClientTransport(transport, reason)
                    }
                }
            }

            override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
                mainHandler.post {
                    if (!active(gatt) || transport.state != ClientState.DISCOVERING) return@post
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        closeClientTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
                        return@post
                    }
                    val service = try {
                        gatt.getService(NearbyProtocol.BLE_SERVICE_UUID)
                    } catch (_: Throwable) {
                        null
                    }
                    val descriptor = service?.getCharacteristic(NearbyProtocol.GATT_DESCRIPTOR_UUID)
                    val up = service?.getCharacteristic(NearbyProtocol.GATT_CONTROL_UP_UUID)
                    val down = service?.getCharacteristic(NearbyProtocol.GATT_CONTROL_DOWN_UUID)
                    val cccd = down?.getDescriptor(NearbyProtocol.CCCD_UUID)
                    if (service == null || descriptor == null || up == null || down == null || cccd == null) {
                        closeClientTransport(transport, NearbyProtocol.REASON_UNSUPPORTED)
                        return@post
                    }
                    transport.upChar = up
                    transport.downChar = down
                    transport.cccd = cccd
                    transport.state = ClientState.READING_DESCRIPTOR
                    val reading = try {
                        gatt.readCharacteristic(descriptor)
                    } catch (_: Throwable) {
                        false
                    }
                    if (!reading) closeClientTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
                }
            }

            override fun onCharacteristicRead(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray,
                status: Int,
            ) {
                handleDescriptorRead(transport, gatt, characteristic, value, status)
            }

            @Deprecated("Deprecated in Java")
            override fun onCharacteristicRead(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
                @Suppress("DEPRECATION")
                handleDescriptorRead(transport, gatt, characteristic, characteristic.value, status)
            }

            override fun onDescriptorWrite(gatt: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
                mainHandler.post {
                    if (!active(gatt) || transport.state != ClientState.ENABLING) return@post
                    if (descriptor.uuid != NearbyProtocol.CCCD_UUID) return@post
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        closeClientTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
                        return@post
                    }
                    transport.state = ClientState.OPEN
                    // The 20 s budget only covers setting up the GATT control
                    // channel. Once it is open the session is long-lived and is
                    // torn down by disconnect/close callbacks instead.
                    transport.timeout?.let { mainHandler.removeCallbacks(it) }
                    transport.timeout = null
                    // This device called connectGatt and initiated the control stream.
                    events.emitControlOpened(transport.transportId, tlsClient = true)
                    // One GATT operation at a time: request a larger MTU and wait for
                    // onMtuChanged (or a short fallback) before the first write.
                    val mtuRequested = try {
                        transport.mtuPending = true
                        gatt.requestMtu(REQUESTED_MTU)
                    } catch (_: Throwable) {
                        false
                    }
                    if (!mtuRequested) {
                        transport.mtuPending = false
                        pumpClient(transport)
                    } else {
                        val fallback = Runnable {
                            if (transport.closed || transport.gatt !== gatt) return@Runnable
                            if (transport.mtuPending) {
                                transport.mtuPending = false
                                pumpClient(transport)
                            }
                        }
                        transport.mtuTimeout = fallback
                        mainHandler.postDelayed(fallback, 1_500L)
                    }
                }
            }

            override fun onCharacteristicWrite(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
                mainHandler.post {
                    if (!active(gatt) || characteristic.uuid != NearbyProtocol.GATT_CONTROL_UP_UUID) return@post
                    if (transport.state != ClientState.OPEN) return@post
                    transport.opTimeout?.let { mainHandler.removeCallbacks(it) }
                    transport.opTimeout = null
                    transport.writeInFlight = false
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        closeClientTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
                        return@post
                    }
                    pumpClient(transport)
                }
            }

            override fun onCharacteristicChanged(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray,
            ) {
                handleNotification(transport, gatt, characteristic, value)
            }

            @Deprecated("Deprecated in Java")
            override fun onCharacteristicChanged(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
                @Suppress("DEPRECATION")
                handleNotification(transport, gatt, characteristic, characteristic.value)
            }

            override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
                mainHandler.post {
                    if (!active(gatt)) return@post
                    transport.mtuTimeout?.let { mainHandler.removeCallbacks(it) }
                    transport.mtuTimeout = null
                    transport.mtuPending = false
                    if (status == BluetoothGatt.GATT_SUCCESS && mtu > transport.mtu) {
                        transport.mtu = maxOf(DEFAULT_MTU, mtu)
                    }
                    pumpClient(transport)
                }
            }
        }
    }

    private fun handleDescriptorRead(
        transport: ClientTransport,
        gatt: BluetoothGatt,
        characteristic: BluetoothGattCharacteristic,
        value: ByteArray?,
        status: Int,
    ) {
        val copy = value?.copyOf()
        mainHandler.post {
            if (transport.closed || transport.gatt !== gatt) return@post
            if (characteristic.uuid != NearbyProtocol.GATT_DESCRIPTOR_UUID) return@post
            if (transport.state != ClientState.READING_DESCRIPTOR) return@post
            val bytes = copy
            if (status != BluetoothGatt.GATT_SUCCESS || bytes == null ||
                NearbyProtocol.parseDescriptor(bytes) == null
            ) {
                closeClientTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
                return@post
            }
            val expected = transport.expectedDescriptor
            if (expected != null && !expected.contentEquals(bytes)) {
                // The remote descriptor changed since discovery: never splice a new identity into this stream.
                closeClientTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
                return@post
            }
            transport.state = ClientState.ENABLING
            val cccd = transport.cccd
            if (cccd == null) {
                closeClientTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
                return@post
            }
            // Register local interest in indications before writing the peer CCCD.
            // Without setCharacteristicNotification the Android framework (observed
            // on EMUI/Android 12) acknowledges and drops incoming indications before
            // dispatching onCharacteristicChanged to the app.
            val down = transport.downChar
            val listening = try {
                down != null && gatt.setCharacteristicNotification(down, true)
            } catch (_: Throwable) {
                false
            }
            if (!listening) {
                closeClientTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
                return@post
            }
            @Suppress("DEPRECATION")
            val enabled = BluetoothGattDescriptor.ENABLE_INDICATION_VALUE
            val writing = try {
                if (Build.VERSION.SDK_INT >= 33) {
                    gatt.writeDescriptor(cccd, enabled) == 0
                } else {
                    @Suppress("DEPRECATION")
                    cccd.value = enabled
                    @Suppress("DEPRECATION")
                    gatt.writeDescriptor(cccd)
                }
            } catch (t: Throwable) {
                false
            }
            if (!writing) closeClientTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
        }
    }

    private fun handleNotification(
        transport: ClientTransport,
        gatt: BluetoothGatt,
        characteristic: BluetoothGattCharacteristic,
        value: ByteArray?,
    ) {
        val copy = value?.copyOf() ?: return
        mainHandler.post {
            if (transport.closed || transport.gatt !== gatt || transport.state != ClientState.OPEN) return@post
            if (characteristic.uuid != NearbyProtocol.GATT_CONTROL_DOWN_UUID) return@post
            events.emitControlBytes(transport.transportId, copy)
        }
    }

    private fun pumpClient(transport: ClientTransport) {
        if (transport.closed || transport.state != ClientState.OPEN || transport.writeInFlight || transport.mtuPending) return
        if (transport.out.pending <= 0) return
        val gatt = transport.gatt ?: return
        val up = transport.upChar ?: return
        val chunk = transport.out.take(minOf(maxOf(1, transport.mtu - 3), MAX_GATT_VALUE_BYTES)) ?: return
        transport.writeInFlight = true
        transport.opTimeout?.let { mainHandler.removeCallbacks(it) }
        val watchdog = Runnable {
            if (!transport.closed && transport.writeInFlight) {
                closeClientTransport(transport, NearbyProtocol.REASON_TIMEOUT)
            }
        }
        transport.opTimeout = watchdog
        mainHandler.postDelayed(watchdog, GATT_OP_TIMEOUT_MS)
        val written = try {
            if (Build.VERSION.SDK_INT >= 33) {
                gatt.writeCharacteristic(up, chunk, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) == 0
            } else {
                @Suppress("DEPRECATION")
                up.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                @Suppress("DEPRECATION")
                up.value = chunk
                @Suppress("DEPRECATION")
                gatt.writeCharacteristic(up)
            }
        } catch (_: Throwable) {
            false
        }
        if (!written) closeClientTransport(transport, NearbyProtocol.REASON_PROTOCOL_ERROR)
    }

    private fun closeClientTransport(transport: ClientTransport, reason: String, emitClosed: Boolean = true) {
        if (transport.closed) return
        transport.closed = true
        transport.reason = reason
        transport.state = ClientState.CLOSED
        transport.opTimeout?.let { mainHandler.removeCallbacks(it) }
        transport.opTimeout = null
        transport.timeout?.let { mainHandler.removeCallbacks(it) }
        transport.timeout = null
        transport.mtuTimeout?.let { mainHandler.removeCallbacks(it) }
        transport.mtuTimeout = null
        transport.mtuPending = false
        clientTransports.remove(transport.transportId)
        transport.out.clear()
        val gatt = transport.gatt
        transport.gatt = null
        if (gatt != null) {
            try {
                gatt.disconnect()
            } catch (_: Throwable) {
            }
            try {
                gatt.close()
            } catch (_: Throwable) {
            }
        }
        if (emitClosed) events.emitControlClosed(transport.transportId, reason)
    }

    private fun closeAllClientTransports(reason: String) {
        for (transport in clientTransports.values.toList()) {
            closeClientTransport(transport, reason)
        }
    }

    // ---------------------------------------------------------------------
    // Scan results + descriptor probes
    // ---------------------------------------------------------------------

    private fun handleRawScanResult(generation: Long, result: ScanResult?) {
        if (result == null) return
        val record = result.scanRecord ?: return
        val matches = try {
            record.serviceUuids?.any { it.uuid == NearbyProtocol.BLE_SERVICE_UUID } == true
        } catch (_: Throwable) {
            false
        }
        if (!matches) return
        val device = result.device ?: return
        val address = safeAddress(device) ?: return
        val now = SystemClock.elapsedRealtime()
        val previous = scanPostTimes[address]
        if (previous != null && now - previous < SCAN_POST_INTERVAL_MS) return
        scanPostTimes[address] = now
        val rssi = result.rssi
        val name = try {
            record.deviceName
        } catch (_: Throwable) {
            null
        }
        mainHandler.post {
            if (!scanning || scanGen != generation) return@post
            handleScanResult(generation, address, name, rssi)
        }
    }

    private fun handleScanResult(
        generation: Long,
        address: String,
        deviceName: String?,
        rssi: Int,
    ) {
        if (!scanning || scanGen != generation) return
        val now = SystemClock.elapsedRealtime()
        val existing = scanned[address]
        val peer = if (existing != null) {
            existing.rssi = rssi
            existing.lastSeen = now
            if (!deviceName.isNullOrBlank()) existing.deviceName = deviceName
            existing
        } else {
            if (scanned.size >= MAX_SCANNED_PEERS) evictOldestScannedPeer()
            val created = ScannedPeer(address, deviceName, rssi, now)
            scanned[address] = created
            created
        }
        if (peer.descriptor != null) {
            emitScannedPeer(peer, force = false)
        } else if (!peer.probeQueued) {
            val retryAfter = probeFailedUntil[address] ?: 0L
            if (now >= retryAfter && probeQueue.size < MAX_PROBE_QUEUE) {
                peer.probeQueued = true
                probeQueue.addLast(address)
                maybeStartNextProbe()
            }
        }
    }

    private fun evictOldestScannedPeer() {
        var oldestAddress: String? = null
        var oldestSeen = Long.MAX_VALUE
        for ((address, peer) in scanned) {
            if (activeProbe?.address == address || peer.probeQueued) continue
            if (peer.lastSeen < oldestSeen) {
                oldestSeen = peer.lastSeen
                oldestAddress = address
            }
        }
        if (oldestAddress == null) {
            // All entries are busy; drop the oldest regardless.
            oldestAddress = scanned.entries.minByOrNull { it.value.lastSeen }?.key
        }
        if (oldestAddress != null) {
            scanned.remove(oldestAddress)
            probeFailedUntil.remove(oldestAddress)
            if (emittedScanHandles.remove(oldestAddress)) {
                events.emitObservationLost(NearbyProtocol.SOURCE_BLE, oldestAddress, dartScanGeneration)
            }
        }
    }

    private fun emitScannedPeer(peer: ScannedPeer, force: Boolean) {
        val descriptor = peer.descriptor ?: return
        val now = SystemClock.elapsedRealtime()
        if (!force && now - peer.lastObserved < OBSERVATION_INTERVAL_MS) return
        peer.lastObserved = now
        emittedScanHandles.add(peer.address)
        events.emitObservation(
            source = NearbyProtocol.SOURCE_BLE,
            sourceHandle = peer.address,
            descriptor = descriptor,
            displayName = peer.deviceName,
            rssi = peer.rssi,
            generation = dartScanGeneration,
        )
    }

    private inner class DescriptorProbe(
        val address: String,
        val device: BluetoothDevice,
        val generation: Long,
    ) {
        var gatt: BluetoothGatt? = null
        var timeout: Runnable? = null
        var finished = false
        var readHandled = false

        val callback: BluetoothGattCallback = object : BluetoothGattCallback() {
            override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
                mainHandler.post {
                    if (finished || activeProbe !== this@DescriptorProbe || scanGen != generation) return@post
                    if (status == BluetoothGatt.GATT_SUCCESS && newState == BluetoothProfile.STATE_CONNECTED) {
                        val started = try {
                            g.discoverServices()
                        } catch (_: Throwable) {
                            false
                        }
                        if (!started) finish(false)
                    } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                        finish(false)
                    }
                }
            }

            override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
                mainHandler.post {
                    if (finished || activeProbe !== this@DescriptorProbe || scanGen != generation) return@post
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        finish(false)
                        return@post
                    }
                    val characteristic = try {
                        g.getService(NearbyProtocol.BLE_SERVICE_UUID)
                            ?.getCharacteristic(NearbyProtocol.GATT_DESCRIPTOR_UUID)
                    } catch (_: Throwable) {
                        null
                    }
                    if (characteristic == null) {
                        finish(false)
                        return@post
                    }
                    val reading = try {
                        g.readCharacteristic(characteristic)
                    } catch (_: Throwable) {
                        false
                    }
                    if (!reading) finish(false)
                }
            }

            override fun onCharacteristicRead(
                g: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray,
                status: Int,
            ) {
                handleRead(value, status)
            }

            @Deprecated("Deprecated in Java")
            override fun onCharacteristicRead(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
                @Suppress("DEPRECATION")
                handleRead(characteristic.value, status)
            }
        }

        private fun handleRead(value: ByteArray?, status: Int) {
            val copy = value?.copyOf()
            mainHandler.post {
                if (finished || readHandled || activeProbe !== this@DescriptorProbe || scanGen != generation) return@post
                readHandled = true
                val parsed = if (status == BluetoothGatt.GATT_SUCCESS) NearbyProtocol.parseDescriptor(copy) else null
                if (parsed != null && copy != null) {
                    val peer = scanned[address]
                    if (peer != null) {
                        peer.descriptor = copy.copyOf()
                        knownDescriptors[address] = copy.copyOf()
                        emitScannedPeer(peer, force = true)
                    }
                    finish(true)
                } else {
                    finish(false)
                }
            }
        }

        fun finish(success: Boolean) {
            if (finished) return
            finished = true
            timeout?.let { mainHandler.removeCallbacks(it) }
            timeout = null
            val g = gatt
            gatt = null
            if (g != null) {
                try {
                    g.disconnect()
                } catch (_: Throwable) {
                }
                try {
                    g.close()
                } catch (_: Throwable) {
                }
            }
            scanned[address]?.probeQueued = false
            if (!success) {
                probeFailedUntil[address] = SystemClock.elapsedRealtime() + PROBE_RETRY_BACKOFF_MS
            }
            if (activeProbe === this) {
                activeProbe = null
                maybeStartNextProbe()
            }
        }
    }

    private fun maybeStartNextProbe() {
        if (!scanning || activeProbe != null) return
        val now = SystemClock.elapsedRealtime()
        while (probeQueue.isNotEmpty()) {
            val address = probeQueue.removeFirst()
            val peer = scanned[address]
            if (peer == null || peer.descriptor != null) {
                peer?.probeQueued = false
                continue
            }
            if ((probeFailedUntil[address] ?: 0L) > now) {
                peer.probeQueued = false
                continue
            }
            val capability = capabilities.check(NearbyProtocol.KEY_GATT_CLIENT)
            if (!capability.available) {
                peer.probeQueued = false
                continue
            }
            val adapter = bluetoothAdapter()
            if (adapter == null) {
                peer.probeQueued = false
                continue
            }
            val device = try {
                adapter.getRemoteDevice(address)
            } catch (_: Throwable) {
                peer.probeQueued = false
                continue
            }
            val probe = DescriptorProbe(address, device, scanGen)
            activeProbe = probe
            val timeout = Runnable {
                if (activeProbe === probe) probe.finish(false)
            }
            probe.timeout = timeout
            mainHandler.postDelayed(timeout, PROBE_TIMEOUT_MS)
            try {
                val gatt = device.connectGatt(context, false, probe.callback, BluetoothDevice.TRANSPORT_LE)
                if (gatt == null) {
                    probe.finish(false)
                } else {
                    probe.gatt = gatt
                }
            } catch (_: Throwable) {
                probe.finish(false)
            }
            return
        }
    }

    private fun stopScanInternal(emitLost: Boolean) {
        scanFailureListener = null
        scanGen += 1
        scanning = false
        val generation = dartScanGeneration
        val callback = scanCallback
        scanCallback = null
        if (callback != null) {
            try {
                bluetoothAdapter()?.bluetoothLeScanner?.stopScan(callback)
            } catch (_: Throwable) {
            }
        }
        activeProbe?.let { probe ->
            probe.finished = true
            probe.timeout?.let { mainHandler.removeCallbacks(it) }
            probe.timeout = null
            val g = probe.gatt
            probe.gatt = null
            if (g != null) {
                try {
                    g.disconnect()
                } catch (_: Throwable) {
                }
                try {
                    g.close()
                } catch (_: Throwable) {
                }
            }
        }
        activeProbe = null
        probeQueue.clear()
        if (emitLost) {
            val lost = emittedScanHandles.toList()
            emittedScanHandles.clear()
            for (address in lost) {
                events.emitObservationLost(NearbyProtocol.SOURCE_BLE, address, generation)
            }
        } else {
            emittedScanHandles.clear()
        }
        scanned.clear()
        scanPostTimes.clear()
        probeFailedUntil.clear()
        dartScanGeneration = 0
    }

    // ---------------------------------------------------------------------
    // Small non-throwing wrappers
    // ---------------------------------------------------------------------

    private fun bluetoothManager(): BluetoothManager? = try {
        context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
    } catch (_: Throwable) {
        null
    }

    private fun bluetoothAdapter(): BluetoothAdapter? = try {
        bluetoothManager()?.adapter
    } catch (_: Throwable) {
        null
    }

    private fun safeAddress(device: BluetoothDevice?): String? = try {
        device?.address
    } catch (_: Throwable) {
        null
    }

    private fun mapScanFailure(errorCode: Int): String = when (errorCode) {
        ScanCallback.SCAN_FAILED_ALREADY_STARTED,
        ScanCallback.SCAN_FAILED_APPLICATION_REGISTRATION_FAILED -> NearbyProtocol.REASON_BUSY
        ScanCallback.SCAN_FAILED_FEATURE_UNSUPPORTED -> NearbyProtocol.REASON_UNSUPPORTED
        else -> NearbyProtocol.REASON_LINK_FAILED
    }

    private fun sendResponseSafe(
        server: BluetoothGattServer,
        device: BluetoothDevice,
        requestId: Int,
        status: Int,
        offset: Int,
        value: ByteArray?,
    ) {
        try {
            server.sendResponse(device, requestId, status, offset, value)
        } catch (_: Throwable) {
        }
    }
}
