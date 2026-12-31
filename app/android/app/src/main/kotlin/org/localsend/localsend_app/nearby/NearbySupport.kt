package org.localsend.localsend_app.nearby

import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.util.concurrent.atomic.AtomicLong

/** Process wide id generator so transport and path ids never collide across radios. */
class NearbyIds {
    private val counter = AtomicLong(0)

    fun next(prefix: String): String = "$prefix-${counter.incrementAndGet()}"
}

/**
 * Small bounded LRU rate limiter used to cap observation callbacks per peer.
 * All access is expected from the main thread, synchronization is defensive.
 */
class NearbyRateLimiter(private val maxKeys: Int, private val minIntervalMs: Long) {
    private val last = LinkedHashMap<String, Long>(16, 0.75f, true)

    fun allow(key: String, now: Long = android.os.SystemClock.elapsedRealtime()): Boolean {
        synchronized(this) {
            val previous = last[key]
            if (previous != null && now - previous < minIntervalMs) return false
            last[key] = now
            if (last.size > maxKeys) {
                val iterator = last.entries.iterator()
                if (iterator.hasNext()) {
                    iterator.next()
                    iterator.remove()
                }
            }
            return true
        }
    }

    fun remove(key: String) {
        synchronized(this) { last.remove(key) }
    }

    fun reset() {
        synchronized(this) { last.clear() }
    }
}

/** Network / address helpers. Never guesses an address: only values reported by the system are used. */
object NearbyNet {
    fun stripScope(address: String?): String? = address?.substringBefore('%')

    /** Bare address without an IPv6 zone suffix. */
    fun hostAddress(address: InetAddress?): String? = stripScope(address?.hostAddress)

    fun isLinkLocalIpv6(address: InetAddress?): Boolean =
        address is Inet6Address && address.isLinkLocalAddress

    /**
     * Interface index for a local interface name. Uses NetworkInterface (available on every
     * supported API level) rather than copying a peer supplied scope.
     */
    fun interfaceIndex(interfaceName: String?): Int {
        if (interfaceName.isNullOrBlank()) return 0
        return try {
            NetworkInterface.getByName(interfaceName)?.index ?: 0
        } catch (_: Throwable) {
            0
        }
    }

    fun interfaceIndexForAddress(address: InetAddress?): Int {
        if (address == null) return 0
        return try {
            NetworkInterface.getByInetAddress(address)?.index ?: 0
        } catch (_: Throwable) {
            0
        }
    }

    /**
     * Formats a local address for Dart. Link-local IPv6 always carries `%<local interface index>`
     * (scope is the local interface index, never a peer-supplied value). Returns null when a
     * link-local address cannot be scoped rather than emitting an ambiguous bare address.
     */
    fun formatLocalHost(address: InetAddress?, interfaceName: String? = null): String? {
        val bare = hostAddress(address) ?: return null
        if (!isLinkLocalIpv6(address)) return bare
        var index = interfaceIndex(interfaceName)
        if (index <= 0) index = interfaceIndexForAddress(address)
        if (index <= 0) index = try { (address as Inet6Address).scopeId } catch (_: Throwable) { 0 }
        return if (index > 0) "$bare%$index" else null
    }

    /**
     * Formats a peer address for Dart. A link-local peer IPv6 address is scoped with THIS
     * device's interface index for the link; the peer's own scope id is never copied.
     */
    fun formatPeerHost(
        address: InetAddress?,
        localInterfaceName: String? = null,
        localAddress: InetAddress? = null,
    ): String? {
        val bare = hostAddress(address) ?: return null
        if (!isLinkLocalIpv6(address)) return bare
        var index = interfaceIndex(localInterfaceName)
        if (index <= 0) index = interfaceIndexForAddress(localAddress)
        return if (index > 0) "$bare%$index" else null
    }

    fun isUsableIpv4(address: InetAddress?): Boolean =
        address is Inet4Address && !address.isLoopbackAddress && !address.isLinkLocalAddress && !address.isAnyLocalAddress

    fun pickIpv4(lp: LinkProperties?): String? {
        val addresses = lp?.linkAddresses ?: return null
        val v4 = addresses.map { it.address }.filter { isUsableIpv4(it) }
        val preferred = v4.firstOrNull { it.isSiteLocalAddress } ?: v4.firstOrNull()
        return preferred?.hostAddress?.let { stripScope(it) }
    }

    fun pickIpv6(lp: LinkProperties?): String? {
        val address = pickIpv6Address(lp) ?: return null
        return formatLocalHost(address, lp?.interfaceName)
    }

    fun pickIpv6Address(lp: LinkProperties?): InetAddress? {
        val addresses = lp?.linkAddresses ?: return null
        val v6 = addresses.map { it.address }
            .filterIsInstance<Inet6Address>()
            .filter { !it.isLoopbackAddress && !it.isAnyLocalAddress && !it.isMulticastAddress }
        val preferred = v6.firstOrNull { !it.isLinkLocalAddress } ?: v6.firstOrNull()
        return preferred
    }

    fun networkRef(network: Network?): String? = try {
        network?.networkHandle?.toString()
    } catch (_: Throwable) {
        null
    }

    fun findNetworkByInterface(cm: ConnectivityManager?, interfaceName: String?): Network? {
        if (cm == null || interfaceName.isNullOrBlank()) return null
        return try {
            cm.allNetworks.firstOrNull { cm.getLinkProperties(it)?.interfaceName == interfaceName }
        } catch (_: Throwable) {
            null
        }
    }

    /** Snapshot of interface name -> IPv4 addresses, used to spot the hotspot interface. */
    fun snapshotIpv4Interfaces(): Map<String, Set<String>> {
        val result = LinkedHashMap<String, Set<String>>()
        try {
            val enumeration = NetworkInterface.getNetworkInterfaces() ?: return result
            while (enumeration.hasMoreElements()) {
                val iface = enumeration.nextElement()
                val addresses = LinkedHashSet<String>()
                try {
                    for (info in iface.interfaceAddresses) {
                        val addr = info.address
                        if (addr is Inet4Address && !addr.isLoopbackAddress && !addr.isLinkLocalAddress) {
                            addr.hostAddress?.let { addresses.add(it) }
                        }
                    }
                } catch (_: Throwable) {
                }
                result[iface.name] = addresses
            }
        } catch (_: Throwable) {
        }
        return result
    }
}
