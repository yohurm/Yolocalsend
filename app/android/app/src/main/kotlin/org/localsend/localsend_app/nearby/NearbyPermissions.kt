package org.localsend.localsend_app.nearby

import android.Manifest
import android.app.Activity
import android.app.Fragment
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper

/**
 * Headless fragment used only to receive onRequestPermissionsResult without
 * changing MainActivity beyond registering the plugin. MainActivity calls
 * super.onRequestPermissionsResult, so the framework fragment receives it.
 */
@Suppress("DEPRECATION")
class NearbyPermissionFragment : Fragment() {
    private var callback: ((Array<out String>, IntArray) -> Unit)? = null
    private var pendingCode: Int = -1
    private var pendingGeneration: Long = -1L

    fun request(
        permissions: Array<String>,
        requestCode: Int,
        generation: Long,
        onResult: (Array<out String>, IntArray) -> Unit,
    ): Boolean {
        if (!isAdded) return false
        pendingCode = requestCode
        pendingGeneration = generation
        callback = onResult
        return try {
            requestPermissions(permissions, requestCode)
            true
        } catch (_: Throwable) {
            callback = null
            pendingCode = -1
            pendingGeneration = -1L
            false
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != pendingCode) return
        val pending = callback
        callback = null
        pendingCode = -1
        pendingGeneration = -1L
        pending?.invoke(permissions, grantResults)
    }

    override fun onDetach() {
        val pending = callback
        callback = null
        pendingCode = -1
        pendingGeneration = -1L
        // Activity destroyed or fragment removed: complete the waiter so Dart
        // can re-read capabilities instead of waiting forever.
        pending?.invoke(emptyArray(), IntArray(0))
        super.onDetach()
    }
}

/**
 * Translates capability keys into the runtime permissions required on the
 * current API level. Only foreground permissions are requested; background
 * location and Android 17's local-network permission stay owned by the app.
 */
class NearbyPermissions(
    private val activity: Activity?,
    private val context: Context,
) {
    companion object {
        const val REQUEST_CODE = 0x4E42 // 20034
        private const val FRAGMENT_TAG = "org.localsend.localsend_app.nearby.permissions"
    }

    private data class PendingRequest(
        val capabilities: List<String>,
        val generation: Long,
        val onComplete: () -> Unit,
    )

    private val mainHandler = Handler(Looper.getMainLooper())
    private val queue = ArrayDeque<PendingRequest>()
    private var inFlight = false
    private var activeGeneration: Long = 0L
    private var activeCallback: (() -> Unit)? = null
    private var requestSequence: Long = 0L
    private var activeRequestCode: Int = -1

    fun requiredPermissions(capabilities: Collection<String>): List<String> {
        val sdk = Build.VERSION.SDK_INT
        val needed = LinkedHashSet<String>()
        for (raw in capabilities) {
            when (raw) {
                NearbyProtocol.KEY_BLE_SCAN -> {
                    if (sdk >= 31) {
                        needed.add(Manifest.permission.BLUETOOTH_SCAN)
                    } else {
                        needed.add(Manifest.permission.ACCESS_FINE_LOCATION)
                    }
                }
                NearbyProtocol.KEY_BLE_ADVERTISE -> {
                    if (sdk >= 31) {
                        needed.add(Manifest.permission.BLUETOOTH_ADVERTISE)
                        // Advertising is connectable and backed by a GATT server.
                        needed.add(Manifest.permission.BLUETOOTH_CONNECT)
                    }
                }
                NearbyProtocol.KEY_GATT_SERVER, NearbyProtocol.KEY_GATT_CLIENT -> {
                    if (sdk >= 31) needed.add(Manifest.permission.BLUETOOTH_CONNECT)
                }
                NearbyProtocol.KEY_AWARE_CONTROL,
                NearbyProtocol.KEY_AWARE_DATA,
                NearbyProtocol.KEY_DIRECT,
                NearbyProtocol.KEY_HOST_HOTSPOT,
                NearbyProtocol.KEY_JOIN_HOTSPOT
                -> {
                    if (sdk >= 33) {
                        needed.add(Manifest.permission.NEARBY_WIFI_DEVICES)
                    } else {
                        needed.add(Manifest.permission.ACCESS_FINE_LOCATION)
                    }
                }
                "notifications", "postNotifications" -> {
                    if (sdk >= 33) needed.add(Manifest.permission.POST_NOTIFICATIONS)
                }
                else -> {
                    // Unknown or non-permission capability (appleP2p, managedStream): nothing to request.
                }
            }
        }
        return needed.toList()
    }

    /**
     * Requests the missing runtime permissions for [capabilities] and invokes
     * [onComplete] on the main thread exactly once. If another request is in
     * flight or no activity is available, completes immediately so the caller
     * can return the current capability snapshot.
     */
    fun request(capabilities: Collection<String>, onComplete: () -> Unit) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            mainHandler.post { request(capabilities, onComplete) }
            return
        }
        val generation = ++requestSequence
        queue.addLast(PendingRequest(capabilities.toList(), generation, onComplete))
        pump()
    }

    /**
     * Runs queued permission requests strictly one at a time. Activity destruction or a late
     * callback is ignored through the generation token and queued callers always complete.
     */
    private fun pump() {
        if (inFlight) return
        val act = activity
        if (act == null || act.isFinishing || act.isDestroyed) {
            val pending = queue.toList()
            queue.clear()
            for (item in pending) safely(item.onComplete)
            return
        }
        val next = queue.removeFirstOrNull() ?: return
        val needed = requiredPermissions(next.capabilities)
        val missing = needed.filter { !isGranted(it) }
        if (missing.isEmpty()) {
            safely(next.onComplete)
            pump()
            return
        }
        val fragment = getOrCreateFragment(act)
        if (fragment == null) {
            safely(next.onComplete)
            pump()
            return
        }
        inFlight = true
        activeGeneration = next.generation
        activeCallback = next.onComplete
        // A distinct request code per launch lets the framework drop callbacks from an older
        // request after Activity recreation or rapid sequential requests.
        activeRequestCode = REQUEST_CODE + (next.generation % 1000L).toInt()
        val started = fragment.request(missing.toTypedArray(), activeRequestCode, next.generation) { _, _ ->
            if (!inFlight || activeGeneration != next.generation) return@request
            finishActive()
        }
        if (!started) {
            finishActive()
        }
    }

    private fun finishActive() {
        if (!inFlight) return
        inFlight = false
        activeGeneration = 0L
        activeRequestCode = -1
        val callback = activeCallback
        activeCallback = null
        safely(callback)
        // Defer the next request so a callback arriving from fragment onDetach never starts a
        // new fragment transaction inside the detach path.
        mainHandler.post { pump() }
    }

    fun cancelPending() {
        // Activity is going away: release every waiter exactly once and ignore later callbacks.
        inFlight = false
        activeGeneration = 0L
        activeRequestCode = -1
        val callback = activeCallback
        activeCallback = null
        safely(callback)
        val pending = queue.toList()
        queue.clear()
        for (item in pending) safely(item.onComplete)
    }

    private fun getOrCreateFragment(act: Activity): NearbyPermissionFragment? {
        return try {
            @Suppress("DEPRECATION")
            val manager = act.fragmentManager
            @Suppress("DEPRECATION")
            val existing = manager.findFragmentByTag(FRAGMENT_TAG) as? NearbyPermissionFragment
            if (existing != null) {
                existing
            } else {
                val created = NearbyPermissionFragment()
                manager.beginTransaction().add(created, FRAGMENT_TAG).commitNowAllowingStateLoss()
                created
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun isGranted(permission: String): Boolean = try {
        // Use the activity when possible so runtime grant state is current.
        (activity ?: context).checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED
    } catch (_: Throwable) {
        false
    }

    private fun safely(callback: (() -> Unit)?) {
        if (callback == null) return
        try {
            callback.invoke()
        } catch (_: Throwable) {
        }
    }
}
