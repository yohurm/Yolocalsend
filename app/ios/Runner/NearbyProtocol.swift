// Shared Apple implementation of the Yolocalsend "nearby" native adapter.
//
// This file is compiled into both the iOS Runner target (app/ios) and the
// macOS Runner target (app/macos). Platform specific parts are guarded with
// `#if os(iOS)` / `#if os(macOS)`.
//
// Channel contract: docs/nearby/engineering-contract.md (sections 1, 4, 5).
// No sensitive values (control bytes, passphrases, tickets, fingerprints)
// are ever written to logs by this code.

import Foundation
import CoreBluetooth

#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif

typealias NearbyEventSink = ([String: Any]) -> Void

/// Constants frozen by `packages/core/src/nearby/mod.rs` and the contract.
enum NearbyProtocol {
    static let version: UInt8 = 1
    static let descriptorLength = 20
    static let maxControlMessageBytes = 8192
    static let bonjourType = "_yolocal._tcp"
    /// Fully qualified service name for Apple's Wi-Fi Aware framework.
    /// Must match the key declared under `WiFiAwareServices` in Info.plist.
    static let awareServiceName = "_yolocal-nearby._tcp"

    static let serviceUUID = CBUUID(string: "f59fb957-702a-4a90-9a7f-058fede2aa9a")
    static let descriptorUUID = CBUUID(string: "762e4203-41f1-4b69-8497-cebeb7c5a6d3")
    static let controlUpUUID = CBUUID(string: "8404c362-2099-40f3-901c-2cbaffadae49")
    static let controlDownUUID = CBUUID(string: "dfdee688-2214-4a57-a5a9-14aa4ff5dba9")

    static let gattServerQueueLabel = "org.localsend.localsend_app.nearby.bluetooth"
    static let bonjourQueueLabel = "org.localsend.localsend_app.nearby.bonjour"
    static let hotspotQueueLabel = "org.localsend.localsend_app.nearby.hotspot"
    static let awareQueueLabel = "org.localsend.localsend_app.nearby.aware"

    /// F04: Apple peer-to-peer discovery (`appleP2p`) and managed data
    /// streams (`managedStream`) are intentionally DISABLED.
    ///
    /// The Bonjour controller is kept in the tree for future work, but its
    /// data path is not connected to the Rust managed-stream bridge yet:
    /// there is no per-connection stream id, no bidirectional flow control,
    /// no restricted-ingress wiring, and the Bonjour listener port was being
    /// mistaken for a regular TCP data endpoint. Until a complete forward
    /// and reverse managed stream implementation is verified end to end,
    /// capabilities must stay false/unsupported, discovery must not emit
    /// `appleP2p` observations, and the managed-stream methods must return
    /// `unsupported`. Do not flip this flag without closing F04 first.
    static let managedDataPathEnabled = false
}

enum NearbyRoleBits {
    static let send: UInt8 = 1
    static let receive: UInt8 = 2
    static let validMask: UInt8 = send | receive
}

/// Capability bits carried in the 20 byte descriptor (`capabilities` u16 BE).
enum NearbyCapabilityBits {
    static let gattControl: UInt16 = 1 << 0
    static let awareControl: UInt16 = 1 << 1
    static let awareData: UInt16 = 1 << 2
    static let direct: UInt16 = 1 << 3
    static let appleP2p: UInt16 = 1 << 4
    static let hostHotspot: UInt16 = 1 << 5
    static let joinHotspot: UInt16 = 1 << 6
    static let managedStream: UInt16 = 1 << 7
    /// Reserved high bits are written as zero and ignored on read.
    static let validMask: UInt16 = 0x00FF
}

/// Unpadded Base64URL as required for `rid` / `attemptId` / `ticket`.
enum NearbyBase64URL {
    static func encode(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ string: String) -> Data? {
        var normalized = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            normalized += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: normalized)
    }
}

/// 20 byte rendezvous descriptor: version, roles, capabilities (u16 BE), rid.
struct NearbyDescriptor {
    let version: UInt8
    let roles: UInt8
    let capabilities: UInt16
    let rid: Data

    init?(bytes: Data) {
        guard bytes.count == NearbyProtocol.descriptorLength else { return nil }
        let raw = [UInt8](bytes)
        guard raw[0] == NearbyProtocol.version else { return nil }
        let roles = raw[1]
        guard roles != 0, (roles & ~NearbyRoleBits.validMask) == 0 else { return nil }
        let capabilities = ((UInt16(raw[2]) << 8) | UInt16(raw[3])) & NearbyCapabilityBits.validMask
        let rid = Data(raw[4..<20])
        self.version = raw[0]
        self.roles = roles
        self.capabilities = capabilities
        self.rid = rid
    }

    func encoded() -> Data {
        var output = Data(capacity: NearbyProtocol.descriptorLength)
        output.append(version)
        output.append(roles)
        output.append(UInt8((capabilities >> 8) & 0xFF))
        output.append(UInt8(capabilities & 0xFF))
        output.append(rid)
        return output
    }

    var ridBase64URL: String {
        return NearbyBase64URL.encode(rid)
    }

    var marker: String {
        return [UInt8](rid.suffix(2)).map { String(format: "%02X", $0) }.joined()
    }

    var hasGattControl: Bool {
        return (capabilities & NearbyCapabilityBits.gattControl) != 0
    }
}

/// DNS-SD TXT record helpers. Entries are length-prefixed `key=value` strings.
enum NearbyTXTRecord {
    static func build(_ entries: [String: String]) -> Data {
        var output = Data()
        for key in entries.keys.sorted() {
            guard let value = entries[key] else { continue }
            let pair = Data("\(key)=\(value)".utf8)
            guard !pair.isEmpty, pair.count <= 255 else { continue }
            output.append(UInt8(pair.count))
            output.append(pair)
        }
        return output
    }

    static func parse(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        var index = data.startIndex
        while index < data.endIndex {
            let length = Int(data[index])
            index = data.index(after: index)
            guard length > 0, data.distance(from: index, to: data.endIndex) >= length else { break }
            let end = data.index(index, offsetBy: length)
            if let text = String(data: Data(data[index..<end]), encoding: .utf8), !text.isEmpty {
                if let separator = text.firstIndex(of: "=") {
                    let key = String(text[..<separator])
                    let value = String(text[text.index(after: separator)...])
                    if !key.isEmpty { result[key] = value }
                } else {
                    result[text] = ""
                }
            }
            index = end
        }
        return result
    }

    /// Parses the contract keys `v`, `role`, `caps`, `rid` into a descriptor.
    static func descriptor(from entries: [String: String]) -> NearbyDescriptor? {
        guard let versionText = entries["v"], let version = UInt8(versionText),
              version == NearbyProtocol.version,
              let rolesText = entries["role"], let roles = UInt8(rolesText),
              let capsText = entries["caps"], let caps = UInt16(capsText),
              let ridText = entries["rid"], let rid = NearbyBase64URL.decode(ridText),
              rid.count == 16 else {
            return nil
        }
        var bytes = Data(capacity: NearbyProtocol.descriptorLength)
        bytes.append(version)
        bytes.append(roles)
        let masked = caps & NearbyCapabilityBits.validMask
        bytes.append(UInt8((masked >> 8) & 0xFF))
        bytes.append(UInt8(masked & 0xFF))
        bytes.append(rid)
        return NearbyDescriptor(bytes: bytes)
    }

    static func entries(for descriptor: NearbyDescriptor) -> [String: String] {
        return [
            "v": "\(descriptor.version)",
            "role": "\(descriptor.roles)",
            "caps": "\(descriptor.capabilities)",
            "rid": descriptor.ridBase64URL,
        ]
    }
}

/// Result of the capability probe, mirroring the keys in contract section 4.
struct NearbyCapabilities {
    var bleAdvertise = false
    var bleScan = false
    var gattServer = false
    var gattClient = false
    var awareControl = false
    var awareData = false
    var direct = false
    var appleP2p = false
    var hostHotspot = false
    var joinHotspot = false
    var managedStream = false
    var reasons: [String: String] = [:]

    func toMap() -> [String: Any] {
        return [
            "bleAdvertise": bleAdvertise,
            "bleScan": bleScan,
            "gattServer": gattServer,
            "gattClient": gattClient,
            "awareControl": awareControl,
            "awareData": awareData,
            "direct": direct,
            "appleP2p": appleP2p,
            "hostHotspot": hostHotspot,
            "joinHotspot": joinHotspot,
            "managedStream": managedStream,
            "reasons": reasons,
        ]
    }
}

/// Builders for every event defined by the channel contract.
enum NearbyEvents {
    static func observation(source: String, sourceHandle: String, descriptor: Data, displayName: String?, rssi: Int?, generation: Int) -> [String: Any] {
        var event: [String: Any] = [
            "type": "observation",
            "source": source,
            "sourceHandle": sourceHandle,
            "descriptor": FlutterStandardTypedData(bytes: descriptor),
            "generation": generation,
        ]
        if let displayName = displayName, !displayName.isEmpty {
            event["displayName"] = displayName
        }
        if let rssi = rssi {
            event["rssi"] = rssi
        }
        return event
    }

    static func observationLost(source: String, sourceHandle: String, generation: Int) -> [String: Any] {
        return [
            "type": "observationLost",
            "source": source,
            "sourceHandle": sourceHandle,
            "generation": generation,
        ]
    }

    static func capabilitiesChanged(_ capabilities: NearbyCapabilities) -> [String: Any] {
        var event = capabilities.toMap()
        event["type"] = "capabilitiesChanged"
        return event
    }

    static func controlOpened(transportId: String) -> [String: Any] {
        return ["type": "controlOpened", "transportId": transportId]
    }

    static func controlBytes(transportId: String, data: Data) -> [String: Any] {
        return [
            "type": "controlBytes",
            "transportId": transportId,
            "data": FlutterStandardTypedData(bytes: data),
        ]
    }

    static func controlClosed(transportId: String, reason: String?) -> [String: Any] {
        var event: [String: Any] = ["type": "controlClosed", "transportId": transportId]
        if let reason = reason { event["reason"] = reason }
        return event
    }

    static func linkReady(pathHandle: String, kind: String, host: String?, port: Int?, localAddress: String?, interfaceName: String?, networkRef: String?) -> [String: Any] {
        var event: [String: Any] = [
            "type": "linkReady",
            "pathHandle": pathHandle,
            "kind": kind,
        ]
        if let host = host, !host.isEmpty { event["host"] = host }
        if let port = port { event["port"] = port }
        if let localAddress = localAddress, !localAddress.isEmpty { event["localAddress"] = localAddress }
        if let interfaceName = interfaceName, !interfaceName.isEmpty { event["interfaceName"] = interfaceName }
        if let networkRef = networkRef, !networkRef.isEmpty { event["networkRef"] = networkRef }
        return event
    }

    static func linkFailed(pathHandle: String, kind: String, reason: String) -> [String: Any] {
        return [
            "type": "linkFailed",
            "pathHandle": pathHandle,
            "kind": kind,
            "reason": reason,
        ]
    }

    static func pathClosed(pathHandle: String) -> [String: Any] {
        return ["type": "pathClosed", "pathHandle": pathHandle]
    }

    static func managedStreamBytes(pathHandle: String, data: Data) -> [String: Any] {
        return [
            "type": "managedStreamBytes",
            "pathHandle": pathHandle,
            "data": FlutterStandardTypedData(bytes: data),
        ]
    }

    static func managedStreamClosed(pathHandle: String) -> [String: Any] {
        return ["type": "managedStreamClosed", "pathHandle": pathHandle]
    }

    static func error(code: String, message: String?) -> [String: Any] {
        var event: [String: Any] = ["type": "error", "code": code]
        if let message = message, !message.isEmpty { event["message"] = message }
        return event
    }
}

/// Opaque `sourceHandle` / `endpointRef` token for Bonjour results discovered by
/// `NWBrowser`. It encodes the service instance triple so that a later
/// `connectControl` / `openManagedStream` call still works after `stopScan`.
enum NearbyBonjourHandle {
    private static let prefix = "yolo-p2p:"

    static func encode(name: String, type: String, domain: String) -> String? {
        let object: [String: String] = ["n": name, "t": type, "d": domain]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return nil }
        return prefix + NearbyBase64URL.encode(data)
    }

    static func decode(_ handle: String) -> (name: String, type: String, domain: String)? {
        guard handle.hasPrefix(prefix) else { return nil }
        let encoded = String(handle.dropFirst(prefix.count))
        guard let data = NearbyBase64URL.decode(encoded),
              let object = try? JSONSerialization.jsonObject(with: data, options: []),
              let dictionary = object as? [String: Any],
              let name = dictionary["n"] as? String, !name.isEmpty,
              let type = dictionary["t"] as? String, !type.isEmpty,
              let domain = dictionary["d"] as? String else {
            return nil
        }
        return (name, type, domain)
    }
}

/// Parameters for `startAdvertising`.
struct NearbyAdvertisingRequest {
    let descriptor: NearbyDescriptor
    let durationMs: Int
}

/// Parameters for `startScan`.
struct NearbyScanRequest {
    let durationMs: Int
    let ble: Bool
    /// Scan generation supplied by Dart (F17). Echoed on every observation
    /// and observationLost event produced by this scan window.
    let generation: Int
}
