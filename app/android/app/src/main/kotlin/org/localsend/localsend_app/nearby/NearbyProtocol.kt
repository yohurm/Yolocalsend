package org.localsend.localsend_app.nearby

import android.util.Base64
import java.util.UUID

/**
 * Fixed identifiers of the nearby discovery/control wire format.
 *
 * These values are frozen in docs/nearby/engineering-contract.md section 1 and
 * docs/nearby/implementation.md ("可互操作的发现格式"). They must stay in sync
 * with packages/core/src/nearby/mod.rs.
 */
object NearbyProtocol {
    const val PROTOCOL_VERSION = 1
    const val DESCRIPTOR_LEN = 20
    const val MAX_CONTROL_MESSAGE_BYTES = 8192

    val BLE_SERVICE_UUID: UUID = UUID.fromString("f59fb957-702a-4a90-9a7f-058fede2aa9a")
    val GATT_DESCRIPTOR_UUID: UUID = UUID.fromString("762e4203-41f1-4b69-8497-cebeb7c5a6d3")
    val GATT_CONTROL_UP_UUID: UUID = UUID.fromString("8404c362-2099-40f3-901c-2cbaffadae49")
    val GATT_CONTROL_DOWN_UUID: UUID = UUID.fromString("dfdee688-2214-4a57-a5a9-14aa4ff5dba9")
    val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

    const val AWARE_SERVICE_NAME = "yolocal-nearby"
    const val BONJOUR_SERVICE_TYPE = "_yolocal._tcp"
    const val DIRECT_CONTROL_PORT = 53318

    // Descriptor roles (byte 1).
    const val ROLE_SEND = 1
    const val ROLE_RECEIVE = 2

    // Descriptor capability bits (u16 big endian, bytes 2..4).
    const val CAP_GATT_CONTROL = 1 shl 0
    const val CAP_AWARE_CONTROL = 1 shl 1
    const val CAP_AWARE_DATA = 1 shl 2
    const val CAP_DIRECT = 1 shl 3
    const val CAP_APPLE_P2P = 1 shl 4
    const val CAP_HOST_HOTSPOT = 1 shl 5
    const val CAP_JOIN_HOTSPOT = 1 shl 6
    const val CAP_MANAGED_STREAM = 1 shl 7

    // Capability map keys used by getCapabilities / requestPermissions.
    const val KEY_BLE_ADVERTISE = "bleAdvertise"
    const val KEY_BLE_SCAN = "bleScan"
    const val KEY_GATT_SERVER = "gattServer"
    const val KEY_GATT_CLIENT = "gattClient"
    const val KEY_AWARE_CONTROL = "awareControl"
    const val KEY_AWARE_DATA = "awareData"
    const val KEY_DIRECT = "direct"
    const val KEY_DIRECT_GROUP = "directGroup"
    const val KEY_APPLE_P2P = "appleP2p"
    const val KEY_HOST_HOTSPOT = "hostHotspot"
    const val KEY_JOIN_HOTSPOT = "joinHotspot"
    const val KEY_MANAGED_STREAM = "managedStream"

    val CAPABILITY_KEYS: List<String> = listOf(
        KEY_BLE_ADVERTISE,
        KEY_BLE_SCAN,
        KEY_GATT_SERVER,
        KEY_GATT_CLIENT,
        KEY_AWARE_CONTROL,
        KEY_AWARE_DATA,
        KEY_DIRECT,
        KEY_DIRECT_GROUP,
        KEY_APPLE_P2P,
        KEY_HOST_HOTSPOT,
        KEY_JOIN_HOTSPOT,
        KEY_MANAGED_STREAM,
    )

    // Failure / availability reasons shared by capabilities and linkFailed.
    const val REASON_UNSUPPORTED = "unsupported"
    const val REASON_PERMISSION_DENIED = "permissionDenied"
    const val REASON_DISABLED = "disabled"
    const val REASON_BUSY = "busy"
    const val REASON_TIMEOUT = "timeout"
    const val REASON_CANCELLED = "cancelled"
    const val REASON_PROTOCOL_ERROR = "protocolError"
    const val REASON_LINK_FAILED = "linkFailed"
    const val REASON_NETWORK_UNAVAILABLE = "networkUnavailable"
    /** Non-terminal availability failure used where the peer/platform cannot run this path. */
    const val REASON_UNAVAILABLE = "unavailable"
    /**
     * NetworkCallback.onUnavailable: the system did not provide a usable network for the
     * request. This is NOT a user rejection; no explicit denial action was observed.
     */
    const val REASON_SYSTEM_UNAVAILABLE = "systemUnavailable"
    /** The hotspot interface/address could not be uniquely attributed after start. */
    const val REASON_INTERFACE_AMBIGUOUS = "interfaceAmbiguous"

    // Hotspot security types carried through LinkParameters (additive field "securityType").
    const val SECURITY_OPEN = "open"
    const val SECURITY_WPA2 = "wpa2"
    const val SECURITY_WPA3 = "wpa3"
    const val SECURITY_WPA2_WPA3 = "wpa2Wpa3"
    const val SECURITY_UNKNOWN = "unknown"

    // Transport names accepted by connectControl.
    const val TRANSPORT_BLE_GATT = "bleGatt"
    const val TRANSPORT_AWARE_MESSAGE = "awareMessage"
    const val TRANSPORT_DIRECT_TCP = "directTcp"
    const val TRANSPORT_MANAGED_STREAM = "managedStream"

    // Observation sources and link kinds.
    const val SOURCE_BLE = "ble"
    const val SOURCE_AWARE = "aware"
    const val SOURCE_DIRECT = "direct"
    const val SOURCE_APPLE_P2P = "appleP2p"

    const val KIND_AWARE = "aware"
    const val KIND_DIRECT = "direct"
    const val KIND_APPLE_P2P = "appleP2p"
    const val KIND_HOTSPOT = "hotspot"

    /**
     * Decodes a 20 byte rendezvous descriptor. Returns null for any malformed
     * input: wrong length, unknown version, invalid role bits or missing rid.
     * Capability reserved bits are ignored as required by the wire contract.
     */
    fun parseDescriptor(bytes: ByteArray?): NearbyDescriptor? {
        if (bytes == null || bytes.size != DESCRIPTOR_LEN) return null
        val version = bytes[0].toInt() and 0xFF
        if (version != PROTOCOL_VERSION) return null
        val roles = bytes[1].toInt() and 0xFF
        if (roles == 0 || (roles and 0xFC) != 0) return null
        val capabilities = ((bytes[2].toInt() and 0xFF) shl 8) or (bytes[3].toInt() and 0xFF)
        val rid = bytes.copyOfRange(4, DESCRIPTOR_LEN)
        if (rid.all { it == 0.toByte() }) {
            // An all-zero rid is not a legitimate random identifier.
            return null
        }
        return NearbyDescriptor(version, roles, capabilities, rid)
    }

    fun encodeDescriptor(roles: Int, capabilities: Int, rid: ByteArray): ByteArray {
        require(rid.size == 16) { "rid must be 16 bytes" }
        val out = ByteArray(DESCRIPTOR_LEN)
        out[0] = PROTOCOL_VERSION.toByte()
        out[1] = (roles and 0xFF).toByte()
        out[2] = ((capabilities ushr 8) and 0xFF).toByte()
        out[3] = (capabilities and 0xFF).toByte()
        System.arraycopy(rid, 0, out, 4, 16)
        return out
    }

    fun base64UrlNoPadding(bytes: ByteArray): String =
        Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)

    fun decodeBase64UrlNoPadding(text: String): ByteArray? {
        if (text.isEmpty() || text.length > 128) return null
        if (text.any { !(it.isLetterOrDigit() || it == '-' || it == '_') }) return null
        return try {
            Base64.decode(text, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    private val MAC_REGEX = Regex("^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$")

    fun isValidMacAddress(address: String?): Boolean = address != null && MAC_REGEX.matches(address)

    fun normalizeMacAddress(address: String): String = address.uppercase()
}

data class NearbyDescriptor(
    val version: Int,
    val roles: Int,
    val capabilities: Int,
    val rid: ByteArray,
) {
    val marker: String
        get() = rid.takeLast(2).joinToString("") { "%02X".format(it.toInt() and 0xFF) }

    fun encodesTo(bytes: ByteArray): Boolean =
        bytes.size == NearbyProtocol.DESCRIPTOR_LEN &&
            bytes[0].toInt() and 0xFF == version &&
            bytes[1].toInt() and 0xFF == roles &&
            (((bytes[2].toInt() and 0xFF) shl 8) or (bytes[3].toInt() and 0xFF)) == capabilities &&
            bytes.copyOfRange(4, NearbyProtocol.DESCRIPTOR_LEN).contentEquals(rid)
}
