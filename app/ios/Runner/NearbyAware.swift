// Wi-Fi Aware adapter for the Yolocalsend "nearby" channel.
//
// Apple's public Wi-Fi Aware framework (`WiFiAware`) exists on iOS/iPadOS 26+
// (and Mac Catalyst) and is paired with the iOS 26 Network.framework
// `NetworkListener` / `NetworkBrowser` / `NetworkConnection` APIs and the
// `WiFiAwareServices` Info.plist declaration plus the
// `com.apple.developer.wifi-aware` entitlement (["Publish", "Subscribe"]).
//
// This wrapper follows that official route:
//  * `NearbyAwareProbe` performs runtime checks with `WACapabilities`,
//    the app's own entitlements and the declared service registry.
//  * `NearbyAwareBridge` is a minimal publish / subscribe / connect wrapper
//    that carries control chunks as Base64 strings over the framework's
//    datagram connection (UDP stack, as in Apple's "Building peer-to-peer
//    apps" sample).
//
// IMPORTANT interoperability boundary:
// The public framework is accessory-oriented: devices must first be paired
// through system UI (DeviceDiscoveryUI / AccessorySetupKit) and it does not
// expose NAN service-info bytes or the Android Wi-Fi Aware pairing/datapath
// handshake that Yolocalsend's 20 byte descriptor and `awareMessage` transport
// rely on. Until real-device interop between Android and Apple is verified,
// `allowsCapabilityRegistration` stays false and the adapter reports
// `awareControl` / `awareData` as unsupported instead of overstating support.
// None of the code below references private symbols.

import Foundation

#if os(iOS) && canImport(WiFiAware)
import WiFiAware
import Network
#endif

struct NearbyAwareAvailability {
    let hostSupported: Bool
    let publishDeclared: Bool
    let subscribeDeclared: Bool
    let canPublish: Bool
    let canSubscribe: Bool
    let reason: String?
}

enum NearbyAwareProbe {
    /// Must only be flipped after Android <-> Apple Aware discovery, pairing,
    /// datapath and bidirectional cancellation have been verified on devices.
    static let allowsCapabilityRegistration = false

    static func availability() -> NearbyAwareAvailability {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *) {
            return NearbyAwareIOS26.probe()
        }
        #endif
        return NearbyAwareAvailability(
            hostSupported: false,
            publishDeclared: false,
            subscribeDeclared: false,
            canPublish: false,
            canSubscribe: false,
            reason: "unsupported"
        )
    }
}

#if os(iOS) && canImport(WiFiAware)

@available(iOS 26.0, *)
private enum NearbyAwareIOS26 {
    static func probe() -> NearbyAwareAvailability {
        // Check the provisioning entitlement first so that a build without
        // `com.apple.developer.wifi-aware` never touches the WiFiAware
        // framework at all.
        let entitlements = NearbyEntitlements.stringArray("com.apple.developer.wifi-aware")
        let wantsPublish = entitlements.contains("Publish")
        let wantsSubscribe = entitlements.contains("Subscribe")
        guard wantsPublish || wantsSubscribe else {
            return NearbyAwareAvailability(
                hostSupported: false,
                publishDeclared: false,
                subscribeDeclared: false,
                canPublish: false,
                canSubscribe: false,
                reason: "permissionDenied"
            )
        }
        let hostSupported = WACapabilities.supportedFeatures.contains(.wifiAware)
        guard hostSupported else {
            return NearbyAwareAvailability(
                hostSupported: false,
                publishDeclared: false,
                subscribeDeclared: false,
                canPublish: false,
                canSubscribe: false,
                reason: "unsupported"
            )
        }
        let publishDeclared = wantsPublish
            && WAPublishableService.allServices[NearbyProtocol.awareServiceName] != nil
        let subscribeDeclared = wantsSubscribe
            && WASubscribableService.allServices[NearbyProtocol.awareServiceName] != nil
        let canPublish = wantsPublish && publishDeclared
        let canSubscribe = wantsSubscribe && subscribeDeclared
        let reason: String? = (canPublish || canSubscribe) ? nil : "unsupported"
        return NearbyAwareAvailability(
            hostSupported: true,
            publishDeclared: publishDeclared,
            subscribeDeclared: subscribeDeclared,
            canPublish: canPublish,
            canSubscribe: canSubscribe,
            reason: reason
        )
    }
}

/// Minimal publish / subscribe / connect wrapper mirroring Apple's official
/// sample (`NetworkListener(for: .wifiAware(...), using: .parameters { ... })`,
/// `NetworkBrowser(for: .wifiAware(...))`, `NetworkConnection(to:using:)`).
/// Control chunks travel as Base64 strings over the datagram connection.
@available(iOS 26.0, *)
final class NearbyAwareBridge {
    typealias AwareConnection = NetworkConnection<Coder<String, String, NetworkJSONCoder>>

    private let queue: DispatchQueue
    private let onMessage: (_ handle: String, _ payload: Data) -> Void
    private let onState: (_ handle: String, _ state: String) -> Void

    private var listenerTask: Task<Void, Never>?
    private var browserTask: Task<Void, Never>?
    private var connectionTasks: [String: Task<Void, Never>] = [:]
    private var connections: [String: AwareConnection] = [:]
    private var endpoints: [String: WAEndpoint] = [:]

    init(
        queue: DispatchQueue,
        onMessage: @escaping (_ handle: String, _ payload: Data) -> Void,
        onState: @escaping (_ handle: String, _ state: String) -> Void
    ) {
        self.queue = queue
        self.onMessage = onMessage
        self.onState = onState
    }

    // MARK: Publisher

    func startPublisher(service: WAPublishableService) {
        stopPublisher()
        let queue = self.queue
        let onMessage = self.onMessage
        let onState = self.onState
        listenerTask = Task { [weak self] in
            do {
                let listener = try NetworkListener(for:
                    .wifiAware(.connecting(to: service, from: .allPairedDevices)),
                    using: .parameters {
                        Coder(receiving: String.self, sending: String.self, using: NetworkJSONCoder()) {
                            UDP()
                        }
                    }
                    .wifiAware { $0.performanceMode = .bulk }
                    .serviceClass(.bestEffort)
                )
                .onStateUpdate { _, state in
                    switch state {
                    case .ready:
                        onState("aware-publish", "ready")
                    case .failed(let error):
                        onState("aware-publish", "failed:\(error)")
                    case .cancelled:
                        onState("aware-publish", "cancelled")
                    default:
                        break
                    }
                }
                try await listener.run { connection in
                    guard let self = self else { return }
                    let handle = "aware-" + UUID().uuidString.lowercased()
                    self.addConnection(
                        connection,
                        handle: handle,
                        queue: queue,
                        onMessage: onMessage,
                        onState: onState
                    )
                }
            } catch {
                onState("aware-publish", "failed:\(error)")
            }
        }
    }

    func stopPublisher() {
        listenerTask?.cancel()
        listenerTask = nil
    }

    // MARK: Subscriber

    func startSubscriber(service: WASubscribableService) {
        stopSubscriber()
        let queue = self.queue
        let onState = self.onState
        browserTask = Task { [weak self] in
            do {
                let browser = NetworkBrowser(for:
                    .wifiAware(.connecting(to: .allPairedDevices, from: service))
                )
                .onStateUpdate { _, state in
                    switch state {
                    case .ready:
                        onState("aware-subscribe", "ready")
                    case .failed(let error):
                        onState("aware-subscribe", "failed:\(error)")
                    case .cancelled:
                        onState("aware-subscribe", "cancelled")
                    default:
                        break
                    }
                }
                _ = try await browser.run { [weak self] discovered in
                    guard let self = self else { return .continue }
                    self.recordEndpoints(discovered, queue: queue)
                    return .continue
                }
            } catch {
                onState("aware-subscribe", "failed:\(error)")
            }
        }
    }

    func stopSubscriber() {
        browserTask?.cancel()
        browserTask = nil
    }

    // MARK: Connection

    func connect(endpoint: WAEndpoint, handle: String) {
        let connection = NetworkConnection(
            to: endpoint,
            using: .parameters {
                Coder(receiving: String.self, sending: String.self, using: NetworkJSONCoder()) {
                    UDP()
                }
            }
            .wifiAware { $0.performanceMode = .bulk }
            .serviceClass(.bestEffort)
        )
        addConnection(
            connection,
            handle: handle,
            queue: queue,
            onMessage: onMessage,
            onState: onState
        )
    }

    func send(handle: String, data: Data) {
        let message = data.base64EncodedString()
        let onState = self.onState
        queue.async { [weak self] in
            guard let self = self, let connection = self.connections[handle] else { return }
            Task {
                do {
                    try await connection.send(message)
                } catch {
                    onState(handle, "sendFailed")
                }
            }
        }
    }

    func closeAll() {
        stopPublisher()
        stopSubscriber()
        queue.async { [weak self] in
            guard let self = self else { return }
            for (_, task) in self.connectionTasks {
                task.cancel()
            }
            self.connectionTasks.removeAll()
            self.connections.removeAll()
            self.endpoints.removeAll()
        }
    }

    // MARK: Private

    private func addConnection(
        _ connection: AwareConnection,
        handle: String,
        queue: DispatchQueue,
        onMessage: @escaping (_ handle: String, _ payload: Data) -> Void,
        onState: @escaping (_ handle: String, _ state: String) -> Void
    ) {
        queue.async { [weak self] in
            self?.connections[handle] = connection
        }
        connection.onStateUpdate { _, state in
            switch state {
            case .ready:
                onState(handle, "ready")
            case .failed(let error):
                onState(handle, "failed:\(error)")
            case .cancelled:
                onState(handle, "cancelled")
            default:
                break
            }
        }
        let task = Task {
            do {
                for try await (message, _) in connection.messages {
                    if let data = Data(base64Encoded: message) {
                        onMessage(handle, data)
                    }
                }
            } catch {
                onState(handle, "failed:\(error)")
            }
        }
        queue.async { [weak self] in
            self?.connectionTasks[handle] = task
        }
    }

    private func recordEndpoints(_ discovered: [WAEndpoint], queue: DispatchQueue) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.endpoints.removeAll()
            for (index, endpoint) in discovered.enumerated() {
                self.endpoints["aware-endpoint-\(index)"] = endpoint
            }
        }
    }
}

#endif

/// Facade used by `NearbyPlugin` on both iOS and macOS. All Aware capabilities
/// stay `unsupported` until `NearbyAwareProbe.allowsCapabilityRegistration`
/// is enabled after real-device verification.
final class NearbyAwareController {
    private let emit: NearbyEventSink
    private let availability: NearbyAwareAvailability
    private var bridgeStorage: AnyObject?
    private var transportHandles: Set<String> = []

    init(emit: @escaping NearbyEventSink) {
        self.emit = emit
        self.availability = NearbyAwareProbe.availability()
    }

    var isEnabled: Bool {
        return NearbyAwareProbe.allowsCapabilityRegistration
            && (availability.canPublish || availability.canSubscribe)
    }

    func startScan(durationMs: Int) {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *), isEnabled, availability.canSubscribe,
           let service = WASubscribableService.allServices[NearbyProtocol.awareServiceName] {
            ensureBridge().startSubscriber(service: service)
        }
        #endif
    }

    func stopScan() {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *), let bridge = bridgeStorage as? NearbyAwareBridge {
            bridge.stopSubscriber()
        }
        #endif
    }

    func connectControl(transportId: String, sourceHandle: String) {
        // The public framework exposes no descriptor/service-info handle that
        // would map to Dart's `sourceHandle`, so no live transport can be
        // created here even in the experimental configuration.
        emit(NearbyEvents.controlClosed(transportId: transportId, reason: "unsupported"))
    }

    func writeControl(transportId: String, data: Data) {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *), isEnabled, let bridge = bridgeStorage as? NearbyAwareBridge {
            bridge.send(handle: transportId, data: data)
        }
        #endif
    }

    func closeControl(transportId: String) {
        transportHandles.remove(transportId)
    }

    func openAwarePath(pathHandle: String, awareHandle: String, passphrase: String, localPort: Int) {
        // `awareHandle` / `passphrase` are intentionally not inspected here:
        // no private symbols or guessed endpoints are used.
        emit(NearbyEvents.linkFailed(
            pathHandle: pathHandle,
            kind: "aware",
            reason: isEnabled ? "linkFailed" : "unsupported"
        ))
    }

    #if os(iOS) && canImport(WiFiAware)
    @available(iOS 26.0, *)
    private func ensureBridge() -> NearbyAwareBridge {
        if let existing = bridgeStorage as? NearbyAwareBridge { return existing }
        let bridge = NearbyAwareBridge(
            queue: DispatchQueue(label: NearbyProtocol.awareQueueLabel),
            onMessage: { _, _ in },
            onState: { _, _ in }
        )
        bridgeStorage = bridge
        return bridge
    }
    #endif
}
