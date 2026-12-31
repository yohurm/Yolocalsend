// Bonjour / Apple peer-to-peer Wi-Fi adapter built on Network.framework.
//
//  * Publishes `_yolocal._tcp` with TXT `v`, `role`, `caps`, `rid` through
//    `NWListener` and accepts incoming ordered streams.
//  * Browses `_yolocal._tcp` through `NWBrowser`, turning TXT records into the
//    20 byte rendezvous descriptor (`source: appleP2p`).
//  * Both the browser and the listener enable `NWParameters.includePeerToPeer`
//    (iOS 13+ / macOS 10.15+) so the system may use its peer-to-peer Wi-Fi
//    (AWDL) transport without requiring a shared access point.
//  * `connectControl(transport: managedStream)` and `openManagedStream` create
//    `NWConnection`s to the system endpoint obtained from the browser result
//    (`sourceHandle` / `endpointRef` encode the Bonjour service instance).
//  * Incoming NWConnections on the listener default to the receiver side of a
//    managed-stream control transport (`controlOpened` / `controlBytes` /
//    `controlClosed`; writes go through `writeControl`). Calling
//    `openManagedStream(pathHandle: H, endpointRef: "")` arms H so the next
//    incoming connection is exposed as the appleP2p data stream for H
//    (`linkReady` / `managedStreamBytes` / `writeManagedStream`).
//
// Managed stream bytes are currently relayed over the Flutter event channel
// (`managedStreamBytes` / `writeManagedStream`, control bytes via
// `controlBytes` / `writeControl`). This is the channel fallback.
//
// F04 STATUS: DISABLED. The plugin must not call `startAdvertising`,
// `startScan`, `connectControl(managedStream)`, or the managed stream methods
// while `NearbyProtocol.managedDataPathEnabled == false`. This controller is
// retained only for the future implementation; its data path is not complete
// enough to advertise as a capability (see NearbyProtocol.swift).
//
// Reserved native bridge for file payloads (R2 C ABI, see contract section 3;
// not called yet because the symbols are not exported by the Rust plugin):
//   u64  yolocalsend_nearby_stream_create(void);
//   usize yolocalsend_nearby_stream_push(u64 id, const uint8_t *ptr, size_t len);
//   usize yolocalsend_nearby_stream_pop(u64 id, uint8_t *buf, size_t cap);
//   void  yolocalsend_nearby_stream_free(u64 id);
// When enabled, the receive loops below should push into the Rust queue only
// while it has budget (64 KiB bound; pause `receive` when full) and the send
// path should `pop` then `connection.send`, freeing the stream on close. Do not
// route file bytes through Flutter channels.
//
// All state is confined to `queue`; Network.framework callbacks are delivered
// on `queue` because every connection/listener/browser is started on it.

import Foundation
import Network

final class NearbyBonjourController {
    private let queue: DispatchQueue
    private let emit: NearbyEventSink
    private let onCapabilitiesChanged: () -> Void

    // Advertising (NWListener)
    private var advertiseGeneration: UInt64 = 0
    private var advertiseTimer: DispatchWorkItem?
    private var listener: NWListener?
    private var advertisingActive = false

    // Scanning (NWBrowser)
    private var scanGeneration: UInt64 = 0
    private var scanTimer: DispatchWorkItem?
    private var browser: NWBrowser?
    private var scanningActive = false
    /// Set when the system reports that local-network access was denied;
    /// surfaced through `capabilityStatus()` and `capabilitiesChanged`.
    private var localNetworkDenied = false
    /// Active observations: sourceHandle -> encoded descriptor.
    private var activeObservations: [String: Data] = [:]

    // Streams
    private var managedStreams: [String: StreamBox] = [:]
    private var controlStreams: [String: StreamBox] = [:]
    /// Handles the coordinator asked us to arm for the next incoming Bonjour
    /// connection (`openManagedStream(pathHandle:endpointRef: "")`).
    private var incomingClaims: [String] = []

    private static let maxPendingSendBytes = 4 * 1024 * 1024
    private static let maxManagedStreams = 64
    private static let connectTimeoutMs = 20_000

    init(emit: @escaping NearbyEventSink, onCapabilitiesChanged: @escaping () -> Void) {
        self.queue = DispatchQueue(label: NearbyProtocol.bonjourQueueLabel)
        self.emit = emit
        self.onCapabilitiesChanged = onCapabilitiesChanged
    }

    /// Thread-safe status for capability reporting (called from the main thread).
    func capabilityStatus() -> (supported: Bool, reason: String?) {
        return queue.sync {
            return (supported: true, reason: localNetworkDenied ? "permissionDenied" : nil)
        }
    }

    // MARK: - Peer-to-peer parameters

    private func makePeerToPeerParameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        return parameters
    }

    // MARK: - Advertising

    func startAdvertising(_ request: NearbyAdvertisingRequest) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.stopAdvertisingInternal(notify: false)
            self.advertiseGeneration &+= 1
            let generation = self.advertiseGeneration

            let descriptor = request.descriptor
            let txtRecord = NearbyTXTRecord.build(NearbyTXTRecord.entries(for: descriptor))
            // Ephemeral, non-identifying Bonjour instance name. The stable
            // rendezvous data lives in the TXT record only.
            let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
            let instanceName = "yls-\(suffix)"

            let listener: NWListener
            do {
                listener = try NWListener(using: self.makePeerToPeerParameters())
            } catch {
                self.emit(NearbyEvents.error(code: "advertiseFailed", message: nil))
                self.onCapabilitiesChanged()
                return
            }
            listener.service = NWListener.Service(
                name: instanceName,
                type: NearbyProtocol.bonjourType,
                domain: nil,
                txtRecord: txtRecord
            )
            listener.stateUpdateHandler = { [weak self] state in
                guard let self = self, generation == self.advertiseGeneration else { return }
                switch state {
                case .ready:
                    self.advertisingActive = true
                    self.localNetworkDenied = false
                    self.onCapabilitiesChanged()
                case .failed(let error):
                    self.advertisingActive = false
                    if self.mapNWError(error) == "permissionDenied" { self.localNetworkDenied = true }
                    self.emit(NearbyEvents.error(code: "advertiseFailed", message: nil))
                    self.onCapabilitiesChanged()
                case .cancelled, .waiting(_):
                    self.advertisingActive = false
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self = self, generation == self.advertiseGeneration else {
                    connection.cancel()
                    return
                }
                self.queue.async {
                    self.handleIncomingConnection(connection)
                }
            }
            self.listener = listener
            listener.start(queue: self.queue)

            let duration = request.durationMs > 0 ? request.durationMs : 120_000
            let item = DispatchWorkItem { [weak self] in
                self?.advertiseTimerFired(generation: generation)
            }
            self.advertiseTimer = item
            self.queue.asyncAfter(deadline: .now() + .milliseconds(duration), execute: item)
        }
    }

    func stopAdvertising() {
        queue.async { [weak self] in
            self?.stopAdvertisingInternal(notify: true)
        }
    }

    private func advertiseTimerFired(generation: UInt64) {
        guard generation == advertiseGeneration, listener != nil else { return }
        stopAdvertisingInternal(notify: true)
    }

    private func stopAdvertisingInternal(notify: Bool) {
        advertiseGeneration &+= 1
        advertiseTimer?.cancel()
        advertiseTimer = nil
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        advertisingActive = false
        if notify { onCapabilitiesChanged() }
    }

    // MARK: - Scanning

    /// Starts browsing `_yolocal._tcp`. On Apple platforms the Bonjour/peer-to-peer
    /// source is the primary Wi-Fi discovery path, so it is started for every
    /// scan window regardless of the `direct` flag (Apple has no Wi-Fi Direct).
    func startScan(durationMs: Int) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.stopScanInternal(notifyCapabilities: false, emitLost: true)
            self.scanGeneration &+= 1
            let generation = self.scanGeneration

            let browser = NWBrowser(
                for: .bonjour(type: NearbyProtocol.bonjourType, domain: nil),
                using: self.makePeerToPeerParameters()
            )
            browser.stateUpdateHandler = { [weak self] state in
                guard let self = self, generation == self.scanGeneration else { return }
                switch state {
                case .ready:
                    if self.localNetworkDenied {
                        self.localNetworkDenied = false
                        self.onCapabilitiesChanged()
                    }
                case .failed(let error):
                    if self.mapNWError(error) == "permissionDenied" { self.localNetworkDenied = true }
                    self.emit(NearbyEvents.error(code: "scanFailed", message: nil))
                    self.onCapabilitiesChanged()
                default:
                    break
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self = self else { return }
                self.queue.async {
                    guard generation == self.scanGeneration else { return }
                    self.reconcile(results: results)
                }
            }
            self.browser = browser
            self.scanningActive = true
            browser.start(queue: self.queue)

            let duration = durationMs > 0 ? durationMs : 15_000
            let item = DispatchWorkItem { [weak self] in
                self?.scanTimerFired(generation: generation)
            }
            self.scanTimer = item
            self.queue.asyncAfter(deadline: .now() + .milliseconds(duration), execute: item)
        }
    }

    func stopScan() {
        queue.async { [weak self] in
            self?.stopScanInternal(notifyCapabilities: true, emitLost: true)
        }
    }

    private func scanTimerFired(generation: UInt64) {
        guard generation == scanGeneration, scanningActive else { return }
        stopScanInternal(notifyCapabilities: true, emitLost: true)
    }

    private func stopScanInternal(notifyCapabilities: Bool, emitLost: Bool) {
        scanGeneration &+= 1
        scanTimer?.cancel()
        scanTimer = nil
        scanningActive = false
        browser?.browseResultsChangedHandler = nil
        browser?.stateUpdateHandler = nil
        browser?.cancel()
        browser = nil
        if emitLost {
            for handle in Array(activeObservations.keys) {
                // Bonjour scanning is disabled by F04; generation 0 is only a
                // placeholder for this dormant path.
                emit(NearbyEvents.observationLost(source: "appleP2p", sourceHandle: handle, generation: 0))
            }
        }
        activeObservations.removeAll()
        if notifyCapabilities { onCapabilitiesChanged() }
    }

    private func reconcile(results: Set<NWBrowser.Result>) {
        guard scanningActive else { return }
        var current: [String: (descriptor: Data, name: String)] = [:]
        for result in results {
            guard case let .service(name, type, domain, _) = result.endpoint else { continue }
            guard case let .bonjour(txtRecord) = result.metadata else { continue }
            guard let descriptor = NearbyTXTRecord.descriptor(from: txtRecord.dictionary) else { continue }
            guard let handle = NearbyBonjourHandle.encode(name: name, type: type, domain: domain) else { continue }
            current[handle] = (descriptor.encoded(), name)
        }

        for handle in Array(activeObservations.keys) where current[handle] == nil {
            activeObservations.removeValue(forKey: handle)
            emit(NearbyEvents.observationLost(source: "appleP2p", sourceHandle: handle, generation: 0))
        }
        for (handle, entry) in current {
            if activeObservations[handle] == entry.descriptor { continue }
            activeObservations[handle] = entry.descriptor
            emit(NearbyEvents.observation(
                source: "appleP2p",
                sourceHandle: handle,
                descriptor: entry.descriptor,
                displayName: entry.name,
                rssi: nil,
                generation: 0
            ))
        }
    }

    // MARK: - Endpoint resolution

    /// Resolves a `sourceHandle` / `endpointRef` / `host`+`port` into a system endpoint.
    /// Only system endpoints are accepted: an opaque Bonjour token emitted by
    /// this adapter or an explicit host/port pair. No default-network dialing
    /// is invented beyond what the coordinator supplied.
    private func resolveEndpoint(reference: String, host: String?, port: Int?) -> NWEndpoint? {
        if let service = NearbyBonjourHandle.decode(reference) {
            return NWEndpoint.service(name: service.name, type: service.type, domain: service.domain, interface: nil)
        }
        var resolvedHost = host
        var resolvedPort = port
        if resolvedHost == nil || resolvedPort == nil {
            // Convenience: accept "host:port" strings as endpointRef.
            if let colon = reference.lastIndex(of: ":"), !reference.contains("["),
               let parsedPort = Int(reference[reference.index(after: colon)...]),
               parsedPort > 0, parsedPort <= 65535 {
                let parsedHost = String(reference[..<colon])
                if !parsedHost.isEmpty, !parsedHost.contains(":") {
                    resolvedHost = parsedHost
                    resolvedPort = parsedPort
                }
            }
        }
        if let resolvedHost = resolvedHost, !resolvedHost.isEmpty,
           let resolvedPort = resolvedPort, resolvedPort > 0, resolvedPort <= 65535,
           let endpointPort = NWEndpoint.Port(rawValue: UInt16(resolvedPort)) {
            return NWEndpoint.hostPort(host: NWEndpoint.Host(resolvedHost), port: endpointPort)
        }
        return nil
    }

    private func endpointHost(_ endpoint: NWEndpoint?) -> String? {
        guard let endpoint = endpoint, case let .hostPort(host, _) = endpoint else { return nil }
        return "\(host)"
    }

    private func endpointPort(_ endpoint: NWEndpoint?) -> Int? {
        guard let endpoint = endpoint, case let .hostPort(_, port) = endpoint else { return nil }
        return Int(port.rawValue)
    }

    private func mapNWError(_ error: NWError) -> String {
        if case let .posix(code) = error {
            if code == .ETIMEDOUT { return "timeout" }
            if code == .ECANCELED { return "cancelled" }
            if code == .EACCES || code == .EPERM { return "permissionDenied" }
            return "linkFailed"
        }
        if case let .dns(code) = error {
            // kDNSServiceErr_PolicyDenied (-65554): local-network access denied.
            if code == -65554 { return "permissionDenied" }
            return "linkFailed"
        }
        if case .tls(_) = error { return "protocolError" }
        return "linkFailed"
    }

    // MARK: - Managed streams (pathHandle)

    private func handleIncomingConnection(_ connection: NWConnection) {
        // A path handle armed through `openManagedStream(pathHandle:endpointRef: "")`
        // reserves the next incoming connection as the appleP2p data stream for
        // that coordinator path handle.
        if !incomingClaims.isEmpty {
            guard managedStreams.count < NearbyBonjourController.maxManagedStreams else {
                connection.cancel()
                return
            }
            let pathHandle = incomingClaims.removeFirst()
            let box = StreamBox(handle: pathHandle, connection: connection)
            box.incoming = true
            box.claimed = true
            managedStreams[pathHandle] = box
            configureManagedStream(box)
            return
        }
        // Otherwise this is the receiver side of a managed-stream control
        // connection (symmetric to the GATT server transport): open it as an
        // incoming control transport.
        guard controlStreams.count < NearbyBonjourController.maxManagedStreams else {
            connection.cancel()
            return
        }
        let transportId = "managed-in-" + UUID().uuidString.lowercased()
        let box = StreamBox(handle: transportId, connection: connection)
        box.incoming = true
        controlStreams[transportId] = box
        configureControlStream(box)
    }

    private func configureManagedStream(_ box: StreamBox) {
        let connection = box.connection
        connection.stateUpdateHandler = { [weak self, weak box] state in
            guard let self = self, let box = box else { return }
            self.queue.async {
                guard !box.closed else { return }
                switch state {
                case .ready:
                    guard !box.ready else { return }
                    box.ready = true
                    box.timeout?.cancel()
                    box.timeout = nil
                    self.emit(NearbyEvents.linkReady(
                        pathHandle: box.handle,
                        kind: "appleP2p",
                        host: self.endpointHost(connection.currentPath?.remoteEndpoint),
                        port: self.endpointPort(connection.currentPath?.remoteEndpoint),
                        localAddress: self.endpointHost(connection.currentPath?.localEndpoint),
                        interfaceName: connection.currentPath?.availableInterfaces.first?.name,
                        networkRef: nil
                    ))
                    self.receiveManagedStream(box)
                    self.pumpSends(box, isControl: false)
                case .failed(let error):
                    let reason = self.mapNWError(error)
                    if reason == "permissionDenied" {
                        self.localNetworkDenied = true
                        self.onCapabilitiesChanged()
                    }
                    self.finishManagedStream(box, reason: reason, forceClosedEvent: false)
                case .cancelled:
                    self.finishManagedStream(box, reason: "cancelled", forceClosedEvent: false)
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
        scheduleConnectTimeout(box: box, isControl: false)
    }

    private func receiveManagedStream(_ box: StreamBox) {
        box.connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self, weak box] data, _, isComplete, error in
            guard let self = self, let box = box else { return }
            self.queue.async {
                guard !box.closed else { return }
                if let data = data, !data.isEmpty {
                    self.emit(NearbyEvents.managedStreamBytes(pathHandle: box.handle, data: data))
                }
                if isComplete || error != nil {
                    let reason: String
                    if let error = error {
                        reason = self.mapNWError(error)
                    } else {
                        reason = "cancelled"
                    }
                    self.finishManagedStream(box, reason: reason, forceClosedEvent: false)
                    return
                }
                self.receiveManagedStream(box)
            }
        }
    }

    private func finishManagedStream(_ box: StreamBox, reason: String, forceClosedEvent: Bool) {
        guard !box.closed else { return }
        box.closed = true
        box.timeout?.cancel()
        box.timeout = nil
        box.connection.stateUpdateHandler = nil
        box.connection.cancel()
        if managedStreams[box.handle] === box {
            managedStreams.removeValue(forKey: box.handle)
        }
        if box.ready || forceClosedEvent {
            emit(NearbyEvents.managedStreamClosed(pathHandle: box.handle))
        } else {
            emit(NearbyEvents.linkFailed(pathHandle: box.handle, kind: "appleP2p", reason: reason))
        }
    }

    func openManagedStream(pathHandle: String, endpointRef: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if let existing = self.managedStreams[pathHandle], !existing.closed {
                // Idempotent: the stream is already open for this pathHandle.
                return
            }
            // An empty endpointRef arms `pathHandle` for the next incoming
            // connection (receiver side of an appleP2p path). The coordinator
            // generates path handles locally, so this keeps linkReady's
            // pathHandle identical on both sides.
            if endpointRef.isEmpty {
                self.claimOrQueueIncoming(pathHandle: pathHandle)
                return
            }
            guard let endpoint = self.resolveEndpoint(reference: endpointRef, host: nil, port: nil) else {
                self.emit(NearbyEvents.linkFailed(pathHandle: pathHandle, kind: "appleP2p", reason: "protocolError"))
                return
            }
            let connection = NWConnection(to: endpoint, using: self.makePeerToPeerParameters())
            let box = StreamBox(handle: pathHandle, connection: connection)
            self.managedStreams[pathHandle] = box
            self.configureManagedStream(box)
        }
    }

    private func claimOrQueueIncoming(pathHandle: String) {
        // Already open (outgoing or previously claimed) or already queued.
        if managedStreams[pathHandle] != nil { return }
        if incomingClaims.contains(pathHandle) { return }
        if incomingClaims.count >= 16 {
            incomingClaims.removeFirst()
        }
        incomingClaims.append(pathHandle)
    }

    func writeManagedStream(pathHandle: String, data: Data) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let box = self.managedStreams[pathHandle], !box.closed else {
                self.emit(NearbyEvents.managedStreamClosed(pathHandle: pathHandle))
                return
            }
            self.enqueueSend(box, data: data)
            if box.ready { self.pumpSends(box, isControl: false) }
        }
    }

    func closeManagedStream(pathHandle: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if let index = self.incomingClaims.firstIndex(of: pathHandle) {
                self.incomingClaims.remove(at: index)
                self.emit(NearbyEvents.managedStreamClosed(pathHandle: pathHandle))
                return
            }
            guard let box = self.managedStreams[pathHandle] else {
                self.emit(NearbyEvents.managedStreamClosed(pathHandle: pathHandle))
                return
            }
            self.finishManagedStream(box, reason: "cancelled", forceClosedEvent: true)
        }
    }

    /// `closePath` closes an appleP2p managed stream if the handle belongs to one.
    /// `pathClosed` itself is emitted by the plugin so every path kind has the
    /// same terminal event.
    func closePath(pathHandle: String) {
        // Synchronous on purpose: called from the platform thread so that the
        // resulting `managedStreamClosed` event is enqueued before the
        // plugin emits the terminal `pathClosed` event.
        queue.sync {
            if let index = incomingClaims.firstIndex(of: pathHandle) {
                incomingClaims.remove(at: index)
                return
            }
            guard let box = managedStreams[pathHandle] else { return }
            finishManagedStream(box, reason: "cancelled", forceClosedEvent: true)
        }
    }

    // MARK: - Control streams (transport = managedStream)

    func connectControl(transportId: String, sourceHandle: String, host: String?, port: Int?) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.controlStreams[transportId] == nil else { return }
            guard let endpoint = self.resolveEndpoint(reference: sourceHandle, host: host, port: port) else {
                self.emit(NearbyEvents.controlClosed(transportId: transportId, reason: "protocolError"))
                return
            }
            let connection = NWConnection(to: endpoint, using: self.makePeerToPeerParameters())
            let box = StreamBox(handle: transportId, connection: connection)
            self.controlStreams[transportId] = box
            self.configureControlStream(box)
        }
    }

    private func configureControlStream(_ box: StreamBox) {
        let connection = box.connection
        connection.stateUpdateHandler = { [weak self, weak box] state in
            guard let self = self, let box = box else { return }
            self.queue.async {
                guard !box.closed else { return }
                switch state {
                case .ready:
                    guard !box.ready else { return }
                    box.ready = true
                    box.timeout?.cancel()
                    box.timeout = nil
                    self.emit(NearbyEvents.controlOpened(transportId: box.handle))
                    self.receiveControlStream(box)
                    self.pumpSends(box, isControl: true)
                case .failed(let error):
                    let reason = self.mapNWError(error)
                    if reason == "permissionDenied" {
                        self.localNetworkDenied = true
                        self.onCapabilitiesChanged()
                    }
                    self.finishControlStream(box, reason: reason)
                case .cancelled:
                    self.finishControlStream(box, reason: "cancelled")
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
        scheduleConnectTimeout(box: box, isControl: true)
    }

    private func receiveControlStream(_ box: StreamBox) {
        box.connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self, weak box] data, _, isComplete, error in
            guard let self = self, let box = box else { return }
            self.queue.async {
                guard !box.closed else { return }
                if let data = data, !data.isEmpty {
                    self.emit(NearbyEvents.controlBytes(transportId: box.handle, data: data))
                }
                if isComplete || error != nil {
                    let reason: String
                    if let error = error {
                        reason = self.mapNWError(error)
                    } else {
                        reason = "cancelled"
                    }
                    self.finishControlStream(box, reason: reason)
                    return
                }
                self.receiveControlStream(box)
            }
        }
    }

    private func finishControlStream(_ box: StreamBox, reason: String) {
        guard !box.closed else { return }
        box.closed = true
        box.timeout?.cancel()
        box.timeout = nil
        box.connection.stateUpdateHandler = nil
        box.connection.cancel()
        if controlStreams[box.handle] === box {
            controlStreams.removeValue(forKey: box.handle)
        }
        emit(NearbyEvents.controlClosed(transportId: box.handle, reason: reason))
    }

    func writeControl(transportId: String, data: Data) {
        queue.async { [weak self] in
            guard let self = self, let box = self.controlStreams[transportId], !box.closed else { return }
            self.enqueueSend(box, data: data)
            if box.ready { self.pumpSends(box, isControl: true) }
        }
    }

    func closeControl(transportId: String) {
        queue.async { [weak self] in
            guard let self = self, let box = self.controlStreams[transportId] else { return }
            self.finishControlStream(box, reason: "cancelled")
        }
    }

    // MARK: - Ordered send queue (both stream kinds)

    private func scheduleConnectTimeout(box: StreamBox, isControl: Bool) {
        let handle = box.handle
        let item = DispatchWorkItem { [weak self, weak box] in
            guard let self = self, let box = box, !box.ready, !box.closed else { return }
            let stillCurrent: Bool
            if isControl {
                stillCurrent = self.controlStreams[handle] === box
            } else {
                stillCurrent = self.managedStreams[handle] === box
            }
            guard stillCurrent else { return }
            if isControl {
                self.finishControlStream(box, reason: "timeout")
            } else {
                self.finishManagedStream(box, reason: "timeout", forceClosedEvent: false)
            }
        }
        box.timeout = item
        queue.asyncAfter(deadline: .now() + .milliseconds(NearbyBonjourController.connectTimeoutMs), execute: item)
    }

    private func enqueueSend(_ box: StreamBox, data: Data) {
        guard !data.isEmpty else { return }
        if box.pendingBytes + data.count > NearbyBonjourController.maxPendingSendBytes {
            // Bounded memory: unread data beyond the budget terminates the stream.
            if controlStreams[box.handle] === box {
                finishControlStream(box, reason: "busy")
            } else {
                finishManagedStream(box, reason: "busy", forceClosedEvent: true)
            }
            return
        }
        box.pendingSends.append(data)
        box.pendingBytes += data.count
    }

    private func pumpSends(_ box: StreamBox, isControl: Bool) {
        guard !box.sending, !box.closed, box.ready, !box.pendingSends.isEmpty else { return }
        let data = box.pendingSends.removeFirst()
        box.pendingBytes -= data.count
        box.sending = true
        box.connection.send(content: data, completion: .contentProcessed { [weak self, weak box] error in
            guard let self = self, let box = box else { return }
            self.queue.async {
                box.sending = false
                guard !box.closed else { return }
                if error != nil {
                    if isControl {
                        self.finishControlStream(box, reason: "linkFailed")
                    } else {
                        self.finishManagedStream(box, reason: "linkFailed", forceClosedEvent: false)
                    }
                    return
                }
                self.pumpSends(box, isControl: isControl)
            }
        })
    }
}

/// One ordered NWConnection plus its bounded outgoing byte queue.
private final class StreamBox {
    var handle: String
    let connection: NWConnection
    var incoming = false
    var claimed = false
    var ready = false
    var closed = false
    var pendingSends: [Data] = []
    var pendingBytes = 0
    var sending = false
    var timeout: DispatchWorkItem?

    init(handle: String, connection: NWConnection) {
        self.handle = handle
        self.connection = connection
    }
}
