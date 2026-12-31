// Temporary hotspot support for the Yolocalsend "nearby" channel.
//
// Apple platforms do not expose a public "LocalOnlyHotspot" equivalent, so
// `hostHotspot` is always unavailable. On iOS the joiner side uses
// NEHotspotConfigurationManager with a WPA/WPA2 configuration (joinOnce), the
// system confirmation dialog is always shown and respected. Before Ready is
// emitted the adapter MUST confirm both the current SSID (via
// NEHotspotNetwork.fetchCurrent, iOS 14+) and a usable IPv4 address on the
// Wi-Fi interface (getifaddrs, en* only); a missing/denied SSID read or a
// missing address fails the join instead of skipping verification.
//
// `NEHotspotConfigurationManager` requires the
// `com.apple.developer.networking.HotspotConfiguration` entitlement (App ID
// capability + provisioning profile). It is NOT added to Runner.entitlements
// automatically because an entitlement missing from the provisioning profile
// breaks code signing; capability reporting checks the entitlement at runtime.
//
// macOS has no public API for an app to join a Wi-Fi network, so `joinHotspot`
// reports `unsupported` there.

import Foundation
import Security
import Darwin

#if os(iOS)
import NetworkExtension
#endif

/// Reads the app's own code-signing entitlements at runtime.
enum NearbyEntitlements {
    static func stringArray(_ key: String) -> [String] {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, key as CFString, nil) else {
            return []
        }
        if let array = value as? [String] { return array }
        return []
    }

    static func boolValue(_ key: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, key as CFString, nil) else {
            return false
        }
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return false
    }
}

final class NearbyHotspotController {
    private let queue: DispatchQueue
    private let emit: NearbyEventSink

    private struct JoinRecord {
        let ssid: String
        let generation: UInt64
        var ready: Bool = false
        var lastFailureReason: String = "networkUnavailable"
        var timeout: DispatchWorkItem?
    }

    private var joins: [String: JoinRecord] = [:]
    private var joinGenerations: [String: UInt64] = [:]

    /// F15: after `NEHotspotConfigurationManager.apply` succeeds we require
    /// both (a) NEHotspotNetwork.fetchCurrent reports the requested SSID and
    /// (b) the Wi-Fi interface has a valid IPv4 address. Poll until both are
    /// observed, bounded by this overall timeout (must stay <= 60 s).
    private static let readyTimeoutMs = 45_000
    private static let readinessPollIntervalMs = 750

    init(emit: @escaping NearbyEventSink) {
        self.queue = DispatchQueue(label: NearbyProtocol.hotspotQueueLabel)
        self.emit = emit
    }

    // MARK: - Capability reporting

    static var isJoinSupported: Bool {
        #if os(iOS) && !targetEnvironment(simulator)
        if #available(iOS 14.0, *) {
            // F15 requires SSID confirmation through NEHotspotNetwork.fetchCurrent
            // (iOS 14+). Without that API a join can never produce Ready.
            return NearbyEntitlements.boolValue("com.apple.developer.networking.HotspotConfiguration")
        }
        return false
        #else
        return false
        #endif
    }

    static var joinUnavailableReason: String {
        #if os(iOS) && !targetEnvironment(simulator)
        if #available(iOS 14.0, *) {
            return NearbyEntitlements.boolValue("com.apple.developer.networking.HotspotConfiguration")
                ? "unsupported"
                : "permissionDenied"
        }
        return "unsupported"
        #else
        return "unsupported"
        #endif
    }

    // MARK: - Commands

    func join(pathHandle: String, ssid: String, passphrase: String) {
        queue.async { [weak self] in
            self?.joinOnQueue(pathHandle: pathHandle, ssid: ssid, passphrase: passphrase)
        }
    }

    /// Removes a temporary join if present. Returns true when this controller
    /// owned a configuration for `pathHandle`. Never emits events; the plugin
    /// emits `pathClosed` for `leaveHotspot` / `closePath`.
    @discardableResult
    func leave(pathHandle: String) -> Bool {
        return queue.sync {
            joinGenerations[pathHandle] = (joinGenerations[pathHandle] ?? 0) &+ 1
            let record = joins.removeValue(forKey: pathHandle)
            #if os(iOS)
            if let record = record {
                record.timeout?.cancel()
                // Only removes configurations this app added.
                NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: record.ssid)
            }
            #endif
            return record != nil
        }
    }

    // MARK: - Join implementation

    private func joinOnQueue(pathHandle: String, ssid: String, passphrase: String) {
        #if os(iOS)
        // Validate before showing any system UI.
        guard !ssid.isEmpty, ssid.utf8.count <= 32 else {
            fail(pathHandle: pathHandle, reason: "protocolError")
            return
        }
        if !passphrase.isEmpty {
            let length = passphrase.utf8.count
            guard length >= 8, length <= 63 else {
                fail(pathHandle: pathHandle, reason: "protocolError")
                return
            }
        }
        guard NearbyHotspotController.isJoinSupported else {
            fail(pathHandle: pathHandle, reason: NearbyHotspotController.joinUnavailableReason)
            return
        }

        if #available(iOS 14.0, *) {
            // Fetch-current based SSID confirmation is available.
        } else {
            fail(pathHandle: pathHandle, reason: "unsupported")
            return
        }

        // A new join for the same path replaces any unfinished attempt.
        if let previous = joins[pathHandle] {
            previous.timeout?.cancel()
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: previous.ssid)
        }
        let generation = (joinGenerations[pathHandle] ?? 0) &+ 1
        joinGenerations[pathHandle] = generation
        joins[pathHandle] = JoinRecord(ssid: ssid, generation: generation)

        let configuration: NEHotspotConfiguration
        if passphrase.isEmpty {
            configuration = NEHotspotConfiguration(ssid: ssid)
        } else {
            // isWEP: false selects WPA/WPA2.
            configuration = NEHotspotConfiguration(ssid: ssid, passphrase: passphrase, isWEP: false)
        }
        // Temporary join: the network is not persisted / auto-joined later.
        configuration.joinOnce = true

        // The system shows its own confirmation dialog. A denied dialog yields
        // an error below; we never bypass it.
        NEHotspotConfigurationManager.shared.apply(configuration) { [weak self] error in
            guard let self = self else { return }
            self.queue.async {
                guard self.joins[pathHandle]?.generation == generation else {
                    // The path was left or failed while the system dialog was
                    // up. Remove any configuration this request may have added.
                    NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
                    return
                }
                if let error = error {
                    let nsError = error as NSError
                    if nsError.domain == NEHotspotConfigurationErrorDomain {
                        if nsError.code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
                            self.beginReadinessCheck(
                                pathHandle: pathHandle,
                                ssid: ssid,
                                generation: generation
                            )
                            return
                        }
                        if nsError.code == NEHotspotConfigurationError.userDenied.rawValue {
                            self.fail(pathHandle: pathHandle, reason: "permissionDenied")
                            return
                        }
                        if nsError.code == NEHotspotConfigurationError.invalidSSID.rawValue
                            || nsError.code == NEHotspotConfigurationError.invalidWPAPassphrase.rawValue {
                            self.fail(pathHandle: pathHandle, reason: "protocolError")
                            return
                        }
                    }
                    self.fail(pathHandle: pathHandle, reason: "linkFailed")
                    return
                }
                self.beginReadinessCheck(
                    pathHandle: pathHandle,
                    ssid: ssid,
                    generation: generation
                )
            }
        }
        #else
        _ = ssid
        _ = passphrase
        fail(pathHandle: pathHandle, reason: "unsupported")
        #endif
    }

    private func beginReadinessCheck(pathHandle: String, ssid: String, generation: UInt64) {
        guard var record = joins[pathHandle], record.generation == generation, !record.ready else { return }
        record.lastFailureReason = "networkUnavailable"
        let timeout = DispatchWorkItem { [weak self] in
            self?.joinTimedOut(pathHandle: pathHandle, generation: generation)
        }
        record.timeout?.cancel()
        record.timeout = timeout
        joins[pathHandle] = record
        queue.asyncAfter(
            deadline: .now() + .milliseconds(NearbyHotspotController.readyTimeoutMs),
            execute: timeout
        )
        pollReadiness(pathHandle: pathHandle, ssid: ssid, generation: generation)
    }

    private func pollReadiness(pathHandle: String, ssid: String, generation: UInt64) {
        guard joins[pathHandle]?.generation == generation, joins[pathHandle]?.ready == false else { return }
        #if os(iOS)
        if #available(iOS 14.0, *) {
            NEHotspotNetwork.fetchCurrent { [weak self] network in
                // Extract Sendable values before hopping back to the serial queue.
                let networkWasNil = network == nil
                let currentSSID = network?.ssid
                guard let self = self else { return }
                self.queue.async {
                    self.handleReadinessSnapshot(
                        pathHandle: pathHandle,
                        requestedSSID: ssid,
                        generation: generation,
                        networkWasNil: networkWasNil,
                        currentSSID: currentSSID
                    )
                }
            }
        } else {
            fail(pathHandle: pathHandle, reason: "unsupported")
        }
        #else
        fail(pathHandle: pathHandle, reason: "unsupported")
        #endif
    }

    private func handleReadinessSnapshot(
        pathHandle: String,
        requestedSSID: String,
        generation: UInt64,
        networkWasNil: Bool,
        currentSSID: String?
    ) {
        guard var record = joins[pathHandle], record.generation == generation, !record.ready else { return }

        if networkWasNil {
            // Cannot read the current network yet (or permission denied).
            // Never skip the SSID check; keep polling until the bounded timeout.
            record.lastFailureReason = "networkUnavailable"
            joins[pathHandle] = record
            scheduleNextReadinessPoll(pathHandle: pathHandle, ssid: requestedSSID, generation: generation)
            return
        }
        guard let currentSSID = currentSSID, !currentSSID.isEmpty else {
            // The network object exists but its SSID is hidden: most likely the
            // app lacks Access WiFi Information / location permission.
            record.lastFailureReason = "permissionDenied"
            joins[pathHandle] = record
            scheduleNextReadinessPoll(pathHandle: pathHandle, ssid: requestedSSID, generation: generation)
            return
        }
        guard currentSSID == requestedSSID else {
            // Definitively associated with a different network.
            fail(pathHandle: pathHandle, reason: "networkUnavailable")
            return
        }
        guard let local = NearbyHotspotController.currentWiFiIPv4() else {
            // SSID is confirmed but no usable IPv4 on the Wi-Fi interface yet.
            record.lastFailureReason = "networkUnavailable"
            joins[pathHandle] = record
            scheduleNextReadinessPoll(pathHandle: pathHandle, ssid: requestedSSID, generation: generation)
            return
        }

        // Both SSID and local Wi-Fi IPv4 are confirmed: emit Ready exactly once.
        record.ready = true
        record.timeout?.cancel()
        record.timeout = nil
        joins[pathHandle] = record
        emit(NearbyEvents.linkReady(
            pathHandle: pathHandle,
            kind: "hotspot",
            host: nil,
            port: nil,
            localAddress: local.address,
            interfaceName: local.interfaceName,
            networkRef: nil
        ))
    }

    private func scheduleNextReadinessPoll(pathHandle: String, ssid: String, generation: UInt64) {
        guard joins[pathHandle]?.generation == generation, joins[pathHandle]?.ready == false else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self = self,
                  let current = self.joins[pathHandle],
                  current.generation == generation,
                  !current.ready else { return }
            self.pollReadiness(pathHandle: pathHandle, ssid: ssid, generation: generation)
        }
        queue.asyncAfter(
            deadline: .now() + .milliseconds(NearbyHotspotController.readinessPollIntervalMs),
            execute: item
        )
    }

    private func joinTimedOut(pathHandle: String, generation: UInt64) {
        guard let record = joins[pathHandle], record.generation == generation, !record.ready else { return }
        let reason = record.lastFailureReason == "permissionDenied" ? "permissionDenied" : "networkUnavailable"
        fail(pathHandle: pathHandle, reason: reason)
    }

    private func fail(pathHandle: String, reason: String) {
        let record = joins.removeValue(forKey: pathHandle)
        #if os(iOS)
        record?.timeout?.cancel()
        if let record = record {
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: record.ssid)
        }
        #endif
        emit(NearbyEvents.linkFailed(pathHandle: pathHandle, kind: "hotspot", reason: reason))
    }

    // MARK: - Local interface address

    /// Returns a usable IPv4 address of a Wi-Fi interface (`en*`, `en0`
    /// preferred). Cellular (`pdp_ip*`), VPN (`utun*`/`ipsec*`), loopback and
    /// AWDL (`awdl*`) interfaces are excluded. Uses getifaddrs only; no
    /// default network or route is modified.
    static func currentWiFiIPv4() -> (address: String, interfaceName: String)? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var fallback: (address: String, interfaceName: String)?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            let entry = pointer.pointee
            cursor = entry.ifa_next
            guard let address = entry.ifa_addr else { continue }
            let flags = Int32(entry.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  Int32(address.pointee.sa_family) == AF_INET else { continue }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len)
            let result = getnameinfo(
                address,
                length,
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: hostBuffer)
            guard isValidIPv4(ip) else { continue }
            if name == "en0" { return (ip, name) }
            if fallback == nil { fallback = (ip, name) }
        }
        return fallback
    }

    /// Rejects 0.0.0.0/8, loopback and IPv4 link-local addresses; a joined
    /// hotspot is expected to assign a normal private/global IPv4 address.
    private static func isValidIPv4(_ text: String) -> Bool {
        var address = in_addr()
        guard inet_pton(AF_INET, text, &address) == 1 else { return false }
        let value = UInt32(bigEndian: address.s_addr)
        let first = UInt8((value >> 24) & 0xFF)
        let second = UInt8((value >> 16) & 0xFF)
        if first == 0 || first == 127 { return false }
        if first == 169 && second == 254 { return false }
        return true
    }
}
