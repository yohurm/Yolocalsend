package org.localsend.localsend_app.nearby

import android.Manifest
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.wifi.WifiManager
import android.net.wifi.aware.WifiAwareManager
import android.os.Build

/**
 * Runtime capability probe. A capability is only reported available when the
 * corresponding hardware/API exists, the required runtime permission is
 * granted and the radio is switched on. Unavailable entries carry one of the
 * contract reasons (unsupported | permissionDenied | disabled | busy).
 */
class NearbyCapabilities(private val context: Context) {
    data class Capability(
        val available: Boolean,
        val reason: String? = null,
        val detail: String? = null,
    ) {
        companion object {
            val OK = Capability(true)
            fun unsupported(detail: String? = null) = Capability(false, NearbyProtocol.REASON_UNSUPPORTED, detail)
            fun permissionDenied(detail: String? = null) = Capability(false, NearbyProtocol.REASON_PERMISSION_DENIED, detail)
            fun disabled(detail: String? = null) = Capability(false, NearbyProtocol.REASON_DISABLED, detail)
            fun busy(detail: String? = null) = Capability(false, NearbyProtocol.REASON_BUSY, detail)
        }
    }

    private val appContext: Context = context.applicationContext
    private val packageManager: PackageManager get() = appContext.packageManager

    fun check(key: String): Capability = collect()[key] ?: Capability.unsupported("unknownCapability")

    /** Flat capability map for getCapabilities / requestPermissions / capabilitiesChanged. */
    fun snapshot(): Map<String, Any?> {
        val collected = collect()
        val result = LinkedHashMap<String, Any?>()
        for (key in NearbyProtocol.CAPABILITY_KEYS) {
            result[key] = collected[key]?.available ?: false
        }
        val reasons = LinkedHashMap<String, String>()
        val details = LinkedHashMap<String, String>()
        for (key in NearbyProtocol.CAPABILITY_KEYS) {
            val cap = collected[key] ?: continue
            if (!cap.available) {
                cap.reason?.let { reasons[key] = it }
                cap.detail?.let { details[key] = it }
            }
        }
        result["reasons"] = reasons
        if (details.isNotEmpty()) result["details"] = details
        return result
    }

    fun collect(): Map<String, Capability> {
        val sdk = Build.VERSION.SDK_INT
        val result = LinkedHashMap<String, Capability>()

        val adapter = bluetoothAdapter()
        val bleHardware = adapter != null && packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE)
        val bluetoothOn = bluetoothStateOn(adapter)

        // --- BLE / GATT ------------------------------------------------------
        val scanPermission = if (sdk >= 31) {
            granted(Manifest.permission.BLUETOOTH_SCAN)
        } else {
            granted(Manifest.permission.ACCESS_FINE_LOCATION)
        }
        result[NearbyProtocol.KEY_BLE_SCAN] = when {
            !bleHardware -> Capability.unsupported("ble")
            !scanPermission -> Capability.permissionDenied("bluetoothScan")
            bluetoothOn == false -> Capability.disabled("bluetooth")
            sdk <= 30 && !locationEnabled() -> Capability.disabled("locationServices")
            else -> Capability.OK
        }

        val advertisePermission = if (sdk >= 31) {
            granted(Manifest.permission.BLUETOOTH_ADVERTISE) && granted(Manifest.permission.BLUETOOTH_CONNECT)
        } else {
            true
        }
        // Null means the probe itself was not permitted (e.g. before BLUETOOTH_CONNECT is granted);
        // only an explicit false reports the hardware as unsupported.
        val supportsAdvertise: Boolean? = try {
            adapter?.isMultipleAdvertisementSupported
        } catch (_: Throwable) {
            null
        }
        result[NearbyProtocol.KEY_BLE_ADVERTISE] = when {
            !bleHardware -> Capability.unsupported("bleAdvertise")
            !advertisePermission -> Capability.permissionDenied("bluetoothAdvertise")
            bluetoothOn != true -> Capability.disabled("bluetooth")
            supportsAdvertise == false -> Capability.unsupported("bleAdvertise")
            else -> Capability.OK
        }

        val connectPermission = sdk < 31 || granted(Manifest.permission.BLUETOOTH_CONNECT)
        result[NearbyProtocol.KEY_GATT_SERVER] = when {
            !bleHardware -> Capability.unsupported("ble")
            !connectPermission -> Capability.permissionDenied("bluetoothConnect")
            bluetoothOn != true -> Capability.disabled("bluetooth")
            else -> Capability.OK
        }
        result[NearbyProtocol.KEY_GATT_CLIENT] = when {
            !bleHardware -> Capability.unsupported("ble")
            !connectPermission -> Capability.permissionDenied("bluetoothConnect")
            bluetoothOn != true -> Capability.disabled("bluetooth")
            else -> Capability.OK
        }

        // --- Wi-Fi shared conditions ----------------------------------------
        val wifiHardware = packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI)
        val wifiManager = wifiManager()
        val wifiOn = try {
            wifiManager?.isWifiEnabled == true
        } catch (_: Throwable) {
            false
        }
        val nearbyWifiPermission = if (sdk >= 33) {
            granted(Manifest.permission.NEARBY_WIFI_DEVICES)
        } else {
            granted(Manifest.permission.ACCESS_FINE_LOCATION)
        }

        // --- Wi-Fi Aware -----------------------------------------------------
        val awareManager = if (sdk >= 26) {
            try {
                appContext.getSystemService(Context.WIFI_AWARE_SERVICE) as? WifiAwareManager
            } catch (_: Throwable) {
                null
            }
        } else {
            null
        }
        val awareHardware = sdk >= 26 && packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_AWARE) && awareManager != null
        val awareAvailable = if (awareHardware) {
            try {
                awareManager?.isAvailable == true
            } catch (_: Throwable) {
                false
            }
        } else {
            false
        }
        fun awareCapability(requireDataPath: Boolean): Capability = when {
            !awareHardware || (requireDataPath && sdk < 29) -> Capability.unsupported("wifiAware")
            !nearbyWifiPermission -> Capability.permissionDenied("nearbyWifi")
            !wifiOn -> Capability.disabled("wifi")
            sdk < 33 && !locationEnabled() -> Capability.disabled("locationServices")
            !awareAvailable -> Capability.disabled("awareUnavailable")
            else -> Capability.OK
        }
        result[NearbyProtocol.KEY_AWARE_CONTROL] = awareCapability(requireDataPath = false)
        result[NearbyProtocol.KEY_AWARE_DATA] = awareCapability(requireDataPath = true)

        // --- Wi-Fi Direct ----------------------------------------------------
        val directHardware = wifiHardware &&
            packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_DIRECT) &&
            wifiP2pManager() != null
        result[NearbyProtocol.KEY_DIRECT] = when {
            !directHardware -> Capability.unsupported("wifiDirect")
            !nearbyWifiPermission -> Capability.permissionDenied("nearbyWifi")
            !wifiOn -> Capability.disabled("wifi")
            !locationEnabled() -> Capability.disabled("locationServices")
            else -> Capability.OK
        }

        result[NearbyProtocol.KEY_DIRECT_GROUP] = if (sdk >= 29) {
            result.getValue(NearbyProtocol.KEY_DIRECT)
        } else Capability.unsupported("directGroup")

        result[NearbyProtocol.KEY_APPLE_P2P] = Capability.unsupported("android")

        // --- LocalOnlyHotspot / Wi-Fi Network Request -----------------------
        result[NearbyProtocol.KEY_HOST_HOTSPOT] = when {
            sdk < 26 || !wifiHardware || wifiManager == null -> Capability.unsupported("localOnlyHotspot")
            !nearbyWifiPermission -> Capability.permissionDenied("nearbyWifi")
            !wifiOn -> Capability.disabled("wifi")
            sdk < 33 && !locationEnabled() -> Capability.disabled("locationServices")
            else -> Capability.OK
        }
        result[NearbyProtocol.KEY_JOIN_HOTSPOT] = when {
            sdk < 29 || !wifiHardware || wifiManager == null -> Capability.unsupported("wifiNetworkSpecifier")
            !nearbyWifiPermission -> Capability.permissionDenied("nearbyWifi")
            !wifiOn -> Capability.disabled("wifi")
            sdk < 33 && !locationEnabled() -> Capability.disabled("locationServices")
            else -> Capability.OK
        }

        result[NearbyProtocol.KEY_MANAGED_STREAM] = Capability.unsupported("android")
        return result
    }

    private fun granted(permission: String): Boolean = try {
        appContext.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED
    } catch (_: Throwable) {
        false
    }

    private fun bluetoothAdapter(): BluetoothAdapter? = try {
        (appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
    } catch (_: Throwable) {
        null
    }

    /**
     * Returns true/false when the adapter state is readable, null when reading
     * it throws (e.g. BLUETOOTH_CONNECT missing on Android 12+). A null state is
     * treated as "not known to be disabled" by callers that already checked
     * their own narrow permission.
     */
    private fun bluetoothStateOn(adapter: BluetoothAdapter?): Boolean? = try {
        adapter?.state == BluetoothAdapter.STATE_ON
    } catch (_: Throwable) {
        null
    }

    private fun wifiManager(): WifiManager? = try {
        appContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    } catch (_: Throwable) {
        null
    }

    private fun wifiP2pManager(): Any? = try {
        appContext.getSystemService(Context.WIFI_P2P_SERVICE)
    } catch (_: Throwable) {
        null
    }

    private fun locationEnabled(): Boolean {
        val manager = try {
            appContext.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
        } catch (_: Throwable) {
            null
        } ?: return true
        return try {
            if (Build.VERSION.SDK_INT >= 28) {
                manager.isLocationEnabled
            } else {
                manager.isProviderEnabled(LocationManager.GPS_PROVIDER) ||
                    manager.isProviderEnabled(LocationManager.NETWORK_PROVIDER)
            }
        } catch (_: Throwable) {
            true
        }
    }

    companion object {
        /** Keys accepted by requestPermissions; the contract keys plus optional notifications. */
        val REQUESTABLE_KEYS: Set<String> = NearbyProtocol.CAPABILITY_KEYS.toSet() + setOf("notifications", "postNotifications")
    }
}
