// Flutter channel bridge for the Yolocalsend "nearby" native adapter.
//
// MethodChannel  org.localsend.localsend_app/nearby
// EventChannel   org.localsend.localsend_app/nearby_events
//
// Contract: docs/nearby/engineering-contract.md section 4.
// All events are delivered on the main thread; Uint8List payloads use
// `FlutterStandardTypedData`. Capability keys are exactly:
// bleAdvertise, bleScan, gattServer, gattClient, awareControl, awareData,
// direct, appleP2p, hostHotspot, joinHotspot, managedStream (+ `reasons`).

import Foundation

#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif

final class NearbyPlugin: NSObject, FlutterStreamHandler {
    static let methodChannelName = "org.localsend.localsend_app/nearby"
    static let eventChannelName = "org.localsend.localsend_app/nearby_events"

    /// The platform channels do not retain their handlers strongly, so the
    /// plugin instance is kept alive here for the lifetime of the process.
    private static var retained: [NearbyPlugin] = []

    private let methodChannel: FlutterMethodChannel
    private let eventChannel: FlutterEventChannel
    private let forwarder: NearbyEventForwarder
    private let ble: NearbyBluetoothController
    private let bonjour: NearbyBonjourController
    private let hotspot: NearbyHotspotController
    private let aware: NearbyAwareController

    private var eventSink: FlutterEventSink?

    /// Routes write/close commands by transportId prefix. Incoming (server
    /// side) control transports such as `ble-gatt-srv-…` and `managed-in-…`
    /// are created by the native side and are never returned from
    /// `connectControl`, so a prefix-based route is required.
    private enum TransportRoute {
        case ble
        case managed
        case aware
    }

    private func route(for transportId: String) -> TransportRoute? {
        if transportId.hasPrefix("bleGatt-") || transportId.hasPrefix("ble-gatt-srv-") {
            return .ble
        }
        if transportId.hasPrefix("managedStream-") || transportId.hasPrefix("managed-in-") {
            return .managed
        }
        if transportId.hasPrefix("awareMessage-") {
            return .aware
        }
        return nil
    }

    // MARK: Registration

    static func register(binaryMessenger: FlutterBinaryMessenger) {
        let plugin = NearbyPlugin(binaryMessenger: binaryMessenger)
        retained.append(plugin)
    }

    private init(binaryMessenger: FlutterBinaryMessenger) {
        let methodChannel = FlutterMethodChannel(
            name: NearbyPlugin.methodChannelName,
            binaryMessenger: binaryMessenger
        )
        let eventChannel = FlutterEventChannel(
            name: NearbyPlugin.eventChannelName,
            binaryMessenger: binaryMessenger
        )
        let forwarder = NearbyEventForwarder()

        self.methodChannel = methodChannel
        self.eventChannel = eventChannel
        self.forwarder = forwarder
        self.ble = NearbyBluetoothController(
            emit: { [forwarder] event in forwarder.emit(event) },
            onCapabilitiesChanged: { [forwarder] in forwarder.capabilitiesChanged() }
        )
        self.bonjour = NearbyBonjourController(
            emit: { [forwarder] event in forwarder.emit(event) },
            onCapabilitiesChanged: { [forwarder] in forwarder.capabilitiesChanged() }
        )
        self.hotspot = NearbyHotspotController(
            emit: { [forwarder] event in forwarder.emit(event) }
        )
        self.aware = NearbyAwareController(
            emit: { [forwarder] event in forwarder.emit(event) }
        )
        super.init()
        forwarder.owner = self

        methodChannel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
        eventChannel.setStreamHandler(self)
    }

    // MARK: FlutterStreamHandler

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        // Push the current snapshot on the next main-loop turn so Dart does not
        // need to poll (and so no event is emitted re-entrantly inside onListen).
        DispatchQueue.main.async { [weak self] in
            self?.emitCapabilities()
        }
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        return nil
    }

    // MARK: Event delivery

    fileprivate func deliverOnMain(_ event: [String: Any]) {
        eventSink?(event)
    }

    private func emitAsync(_ event: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            self?.deliverOnMain(event)
        }
    }

    fileprivate func emitCapabilities() {
        guard let sink = eventSink else { return }
        sink(NearbyEvents.capabilitiesChanged(currentCapabilities()))
    }

    fileprivate func currentCapabilities() -> NearbyCapabilities {
        var capabilities = NearbyCapabilities()

        // Bluetooth: real radio/authorization state of the two CB managers.
        // Before either manager is created the state is `.unknown` ("disabled").
        let bleStates = ble.stateSnapshot()
        let peripheralReason = NearbyBluetoothController.unavailabilityReason(for: bleStates.peripheral)
        if let reason = peripheralReason {
            capabilities.reasons["bleAdvertise"] = reason
            capabilities.reasons["gattServer"] = reason
        } else {
            capabilities.bleAdvertise = true
            capabilities.gattServer = true
        }
        let centralReason = NearbyBluetoothController.unavailabilityReason(for: bleStates.central)
        if let reason = centralReason {
            capabilities.reasons["bleScan"] = reason
            capabilities.reasons["gattClient"] = reason
        } else {
            capabilities.bleScan = true
            capabilities.gattClient = true
        }

        // F04: Apple peer-to-peer discovery and managed data streams are not
        // connected to the Rust managed-stream bridge yet. Report them as
        // unavailable (unsupported) until the full forward/reverse managed
        // stream path is implemented and verified.
        capabilities.appleP2p = false
        capabilities.managedStream = false
        capabilities.reasons["appleP2p"] = "unsupported"
        capabilities.reasons["managedStream"] = "unsupported"

        // No Wi-Fi Direct / Aware interop or host hotspot on Apple platforms.
        // Apple Aware remains disabled until real-device interop is verified;
        // it must not be advertised as usable.
        capabilities.direct = false
        capabilities.reasons["direct"] = "unsupported"
        capabilities.hostHotspot = false
        capabilities.reasons["hostHotspot"] = "unsupported"
        capabilities.awareControl = false
        capabilities.awareData = false
        capabilities.reasons["awareControl"] = "unsupported"
        capabilities.reasons["awareData"] = "unsupported"

        // Join hotspot: iOS only, and only when the provisioning profile
        // carries the HotspotConfiguration entitlement.
        if NearbyHotspotController.isJoinSupported {
            capabilities.joinHotspot = true
        } else {
            capabilities.joinHotspot = false
            capabilities.reasons["joinHotspot"] = NearbyHotspotController.joinUnavailableReason
        }
        return capabilities
    }

    // MARK: Method channel

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "getCapabilities":
            result(currentCapabilities().toMap())

        case "requestPermissions":
            let requested = (args["capabilities"] as? [String]) ?? []
            let all = requested.isEmpty
            let needsCentral = all || requested.contains("bleScan") || requested.contains("gattClient")
            let needsPeripheral = all || requested.contains("bleAdvertise") || requested.contains("gattServer")
            // Creating the CB managers triggers the Bluetooth permission prompt.
            // Local-network (Bonjour) permission is prompted by the first
            // NWBrowser / NWListener use; there is no separate request API.
            ble.requestPermissions(needsCentral: needsCentral, needsPeripheral: needsPeripheral)
            result(currentCapabilities().toMap())

        case "startAdvertising":
            guard let descriptorBytes = bytesArg(args, "descriptor"),
                  let descriptor = NearbyDescriptor(bytes: descriptorBytes) else {
                result(FlutterError(code: "invalidArgument", message: "descriptor must be a valid 20 byte descriptor", details: nil))
                return
            }
            // `rid`, `roles` and `capabilities` arguments are represented by the
            // descriptor itself; the descriptor is authoritative so BLE and
            // Bonjour can never advertise contradicting values.
            let request = NearbyAdvertisingRequest(
                descriptor: descriptor,
                durationMs: intArg(args, "durationMs", default: 0)
            )
            // F04: Bonjour peer-to-peer advertising is disabled until the
            // managed data path is complete. BLE (service UUID only) is the
            // only advertising source on Apple platforms for now.
            let started = ble.startAdvertising(request)
            result(started)

        case "stopAdvertising":
            ble.stopAdvertising()
            result(nil)

        case "startScan":
            let durationMs = intArg(args, "durationMs", default: 15_000)
            let bleWanted = boolArg(args, "ble", default: false)
            let awareWanted = boolArg(args, "aware", default: false)
            let generation = intArg(args, "generation", default: 0)
            // `direct` is accepted for contract compatibility; Apple has no
            // Wi-Fi Direct and no enabled Apple P2P source (F04). Do not start
            // Bonjour browsing or emit appleP2p observations here.
            let started = ble.startScan(NearbyScanRequest(
                durationMs: durationMs,
                ble: bleWanted,
                generation: generation
            ))
            if awareWanted { aware.startScan(durationMs: durationMs) }
            result(started)

        case "stopScan":
            ble.stopScan()
            aware.stopScan()
            result(nil)

        case "connectControl":
            guard let transport = stringArg(args, "transport"),
                  let sourceHandle = stringArg(args, "sourceHandle") else {
                result(FlutterError(code: "invalidArgument", message: "transport and sourceHandle are required", details: nil))
                return
            }
            switch transport {
            case "bleGatt":
                let transportId = transport + "-" + UUID().uuidString.lowercased()
                ble.connectControl(transportId: transportId, sourceHandle: sourceHandle)
                result(["transportId": transportId])
            case "managedStream":
                // F04: the Apple managed-stream control transport is closed
                // together with the managed data path.
                result(FlutterError(
                    code: "unsupported",
                    message: "Apple managed stream transport is unavailable until the managed data path is implemented",
                    details: nil
                ))
            case "awareMessage":
                let transportId = transport + "-" + UUID().uuidString.lowercased()
                aware.connectControl(transportId: transportId, sourceHandle: sourceHandle)
                result(["transportId": transportId])
            case "directTcp":
                result(FlutterError(
                    code: "unsupported",
                    message: "Wi-Fi Direct is not available on Apple platforms",
                    details: nil
                ))
            default:
                let transportId = transport + "-" + UUID().uuidString.lowercased()
                emitAsync(NearbyEvents.controlClosed(transportId: transportId, reason: "unsupported"))
                result(["transportId": transportId])
            }

        case "writeControl":
            guard let transportId = stringArg(args, "transportId"),
                  let data = bytesArg(args, "data") else {
                result(FlutterError(code: "invalidArgument", message: "transportId and data are required", details: nil))
                return
            }
            switch route(for: transportId) {
            case .ble?:
                ble.writeControl(transportId: transportId, data: data)
            case .managed?:
                result(FlutterError(
                    code: "unsupported",
                    message: "Apple managed stream data transport is unavailable",
                    details: nil
                ))
                return
            case .aware?:
                aware.writeControl(transportId: transportId, data: data)
            case nil:
                result(FlutterError(code: "notFound", message: "unknown transport", details: nil))
                return
            }
            result(nil)

        case "closeControl":
            guard let transportId = stringArg(args, "transportId") else {
                result(FlutterError(code: "invalidArgument", message: "transportId is required", details: nil))
                return
            }
            switch route(for: transportId) {
            case .ble?:
                ble.closeControl(transportId: transportId)
            case .managed?:
                if NearbyProtocol.managedDataPathEnabled {
                    bonjour.closeControl(transportId: transportId)
                }
            case .aware?:
                aware.closeControl(transportId: transportId)
            case nil:
                break
            }
            result(nil)

        case "openAwarePath":
            guard let pathHandle = stringArg(args, "pathHandle") else {
                result(FlutterError(code: "invalidArgument", message: "pathHandle is required", details: nil))
                return
            }
            aware.openAwarePath(
                pathHandle: pathHandle,
                awareHandle: stringArg(args, "awareHandle") ?? "",
                passphrase: stringArg(args, "passphrase") ?? "",
                localPort: intArg(args, "localPort", default: 0)
            )
            result(nil)

        case "openDirectGroup":
            guard let pathHandle = stringArg(args, "pathHandle") else {
                result(FlutterError(code: "invalidArgument", message: "pathHandle is required", details: nil))
                return
            }
            emitAsync(NearbyEvents.linkFailed(pathHandle: pathHandle, kind: "direct", reason: "unsupported"))
            result(nil)

        case "closePath":
            guard let pathHandle = stringArg(args, "pathHandle") else {
                result(FlutterError(code: "invalidArgument", message: "pathHandle is required", details: nil))
                return
            }
            if NearbyProtocol.managedDataPathEnabled {
                bonjour.closePath(pathHandle: pathHandle)
            }
            _ = hotspot.leave(pathHandle: pathHandle)
            emitAsync(NearbyEvents.pathClosed(pathHandle: pathHandle))
            result(nil)

        case "startHotspot":
            // Apple platforms do not provide a LocalOnlyHotspot equivalent.
            result(FlutterError(code: "unsupported", message: "Hosting a local-only hotspot is not available on Apple platforms", details: nil))
            return

        case "stopHotspot":
            result(nil)

        case "joinHotspot":
            guard let pathHandle = stringArg(args, "pathHandle"),
                  let ssid = stringArg(args, "ssid") else {
                result(FlutterError(code: "invalidArgument", message: "pathHandle and ssid are required", details: nil))
                return
            }
            // Do not report success when the signed entitlement / platform
            // capability is absent; the caller expects an explicit failure.
            guard NearbyHotspotController.isJoinSupported else {
                result(FlutterError(
                    code: NearbyHotspotController.joinUnavailableReason,
                    message: "Joining a Wi-Fi hotspot is not available on this build",
                    details: nil
                ))
                return
            }
            hotspot.join(
                pathHandle: pathHandle,
                ssid: ssid,
                passphrase: stringArg(args, "passphrase") ?? ""
            )
            result(nil)

        case "leaveHotspot":
            guard let pathHandle = stringArg(args, "pathHandle") else {
                result(FlutterError(code: "invalidArgument", message: "pathHandle is required", details: nil))
                return
            }
            _ = hotspot.leave(pathHandle: pathHandle)
            emitAsync(NearbyEvents.pathClosed(pathHandle: pathHandle))
            result(nil)

        case "openManagedStream":
            guard let pathHandle = stringArg(args, "pathHandle") else {
                result(FlutterError(code: "invalidArgument", message: "pathHandle is required", details: nil))
                return
            }
            _ = pathHandle
            // F04: no managed stream is exposed until the forward/reverse
            // managed flow (stream ids, flow control, restricted ingress) is
            // implemented and verified.
            result(FlutterError(
                code: "unsupported",
                message: "Apple managed data streams are unavailable",
                details: nil
            ))

        case "writeManagedStream":
            guard let pathHandle = stringArg(args, "pathHandle"),
                  let data = bytesArg(args, "data") else {
                result(FlutterError(code: "invalidArgument", message: "pathHandle and data are required", details: nil))
                return
            }
            _ = pathHandle
            _ = data
            result(FlutterError(
                code: "unsupported",
                message: "Apple managed data streams are unavailable",
                details: nil
            ))

        case "closeManagedStream":
            guard let pathHandle = stringArg(args, "pathHandle") else {
                result(FlutterError(code: "invalidArgument", message: "pathHandle is required", details: nil))
                return
            }
            _ = pathHandle
            result(FlutterError(
                code: "unsupported",
                message: "Apple managed data streams are unavailable",
                details: nil
            ))

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: Argument parsing

    private func stringArg(_ args: [String: Any], _ key: String) -> String? {
        return args[key] as? String
    }

    private func intArg(_ args: [String: Any], _ key: String, default defaultValue: Int) -> Int {
        if let number = args[key] as? NSNumber { return number.intValue }
        if let value = args[key] as? Int { return value }
        return defaultValue
    }

    private func boolArg(_ args: [String: Any], _ key: String, default defaultValue: Bool) -> Bool {
        if let value = args[key] as? Bool { return value }
        if let number = args[key] as? NSNumber { return number.boolValue }
        return defaultValue
    }

    private func bytesArg(_ args: [String: Any], _ key: String) -> Data? {
        if let typed = args[key] as? FlutterStandardTypedData { return typed.data }
        if let data = args[key] as? Data { return data }
        return nil
    }
}

/// Breaks the retain cycle between controllers (which hold the `emit`
/// closures) and the plugin. Events are always hopped to the main thread.
private final class NearbyEventForwarder {
    weak var owner: NearbyPlugin?

    func emit(_ event: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            self?.owner?.deliverOnMain(event)
        }
    }

    func capabilitiesChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.owner?.emitCapabilities()
        }
    }
}
