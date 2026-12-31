// CoreBluetooth adapter for the Yolocalsend "nearby" channel.
//
// Roles:
//  * Advertiser + GATT server: advertises the fixed service UUID only, exposes
//    the 20 byte descriptor characteristic (read), the control "up"
//    characteristic (write with response) and the control "down"
//    characteristic (indicate).
//  * Central + GATT client: filters by the service UUID, connects, reads the
//    descriptor, subscribes to indications and serialises chunked writes using
//    the negotiated `maximumWriteValueLength(for: .withResponse)`.
//
// Every mutable field is confined to `queue`. Delegate callbacks arrive on the
// same queue because it is passed to the CB manager initialisers. Delivered
// events are marshalled to the main thread by `NearbyPlugin`.
//
// State restoration:
//  * CBCentralManagerOptionRestoreIdentifierKey / CBPeripheralManagerOptionRestoreIdentifierKey
//    are supplied and `willRestoreState` is implemented. TLS/control session
//    state cannot survive a process relaunch, so restored peripherals/services
//    are only retained; the Dart layer starts fresh advertising/scanning.

import Foundation
import CoreBluetooth

final class NearbyBluetoothController: NSObject {
    private let queue: DispatchQueue
    private let emit: NearbyEventSink
    private let onCapabilitiesChanged: () -> Void

    // MARK: Managers and radio state

    private var centralManager: CBCentralManager?
    private var peripheralManager: CBPeripheralManager?
    private var centralState: CBManagerState = .unknown
    private var peripheralState: CBManagerState = .unknown

    // MARK: Advertising / GATT server

    private var advertiseGeneration: UInt64 = 0
    private var advertiseTimer: DispatchWorkItem?
    private var advertisingRequested = false
    private var advertisingActive = false
    private var advertisingServiceAdded = false
    private var descriptorData: Data?
    private var descriptorCharacteristic: CBMutableCharacteristic?
    private var controlUpCharacteristic: CBMutableCharacteristic?
    private var controlDownCharacteristic: CBMutableCharacteristic?
    private var restoredServices: [CBMutableService] = []

    private var subscribedCentrals: [UUID: CBCentral] = [:]
    private var serverTransports: [String: GattServerTransport] = [:]
    private var serverTransportByCentral: [UUID: String] = [:]

    // MARK: Scanning / GATT client

    private var scanGeneration: UInt64 = 0
    private var scanTimer: DispatchWorkItem?
    private var scanRequested = false
    private var scanningActive = false
    private var scanWantsBle = false
    /// Dart-provided generation of the current scan window (F17). Echoed in
    /// every `observation` / `observationLost` event for this window.
    private var scanRequestGeneration = 0

    /// Peripherals connected (or connecting) only to read their descriptor.
    private var scanPeripherals: [UUID: CBPeripheral] = [:]
    private var scanReadState: [UUID: ScanReadState] = [:]
    /// Internal scan-epoch token for each in-flight descriptor read. A late
    /// callback whose token differs from `scanGeneration` belongs to an old
    /// scan window and must not produce events.
    private var scanReadToken: [UUID: UInt64] = [:]
    /// Peripherals that produced a valid observation in the current scan.
    private var observedPeripherals: [UUID: CBPeripheral] = [:]
    private var observedDescriptors: [UUID: Data] = [:]
    private var observedRSSI: [UUID: Int] = [:]
    private var observedGenerations: [UUID: Int] = [:]
    private var restoredPeripherals: [CBPeripheral] = []

    /// Control transports created by `connectControl(transport: bleGatt)`.
    private var transports: [String: GattCentralTransport] = [:]
    private var transportIdByPeripheral: [UUID: String] = [:]

    // MARK: Init

    init(emit: @escaping NearbyEventSink, onCapabilitiesChanged: @escaping () -> Void) {
        self.queue = DispatchQueue(label: NearbyProtocol.gattServerQueueLabel)
        self.emit = emit
        self.onCapabilitiesChanged = onCapabilitiesChanged
        super.init()
    }

    /// Thread-safe snapshot for capability reporting (called from the main thread).
    func stateSnapshot() -> (central: CBManagerState, peripheral: CBManagerState) {
        return queue.sync {
            return (central: centralState, peripheral: peripheralState)
        }
    }

    // MARK: Public commands (called from the platform thread)

    func requestPermissions(needsCentral: Bool, needsPeripheral: Bool) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if needsCentral { self.ensureCentral() }
            if needsPeripheral { self.ensurePeripheral() }
        }
    }

    @discardableResult
    func startAdvertising(_ request: NearbyAdvertisingRequest) -> Bool {
        return queue.sync {
            self.advertiseGeneration &+= 1
            let generation = self.advertiseGeneration
            self.advertiseTimer?.cancel()
            self.advertiseTimer = nil
            self.advertisingRequested = true
            self.advertisingActive = false
            self.descriptorData = request.descriptor.encoded()
            let duration = request.durationMs > 0 ? request.durationMs : 120_000
            self.ensurePeripheral()
            self.configureAdvertising()
            self.onCapabilitiesChanged()
            let item = DispatchWorkItem { [weak self] in
                self?.advertiseTimerFired(generation: generation)
            }
            self.advertiseTimer = item
            self.queue.asyncAfter(deadline: .now() + .milliseconds(duration), execute: item)
            // BLE is the only advertising source (Bonjour is disabled by F04).
            return self.peripheralState == .poweredOn
        }
    }

    func stopAdvertising() {
        queue.async { [weak self] in
            self?.stopAdvertisingInternal(notify: true)
        }
    }

    @discardableResult
    func startScan(_ request: NearbyScanRequest) -> Bool {
        return queue.sync {
            // Stop a previous window first (idempotent re-start).
            self.stopScanInternal(notifyCapabilities: false, emitLost: true)
            self.scanGeneration &+= 1
            let generation = self.scanGeneration
            self.scanRequested = true
            self.scanWantsBle = request.ble
            self.scanRequestGeneration = request.generation
            let duration = request.durationMs > 0 ? request.durationMs : 15_000
            // Only touch CoreBluetooth (and trigger the permission prompt) when
            // a BLE scan was actually requested.
            if request.ble {
                self.ensureCentral()
                self.beginScanIfPossible()
            }
            self.onCapabilitiesChanged()
            let item = DispatchWorkItem { [weak self] in
                self?.scanTimerFired(generation: generation)
            }
            self.scanTimer = item
            self.queue.asyncAfter(deadline: .now() + .milliseconds(duration), execute: item)
            // No source actually started if BLE was not requested or the
            // central is not powered on (Apple P2P/Aware are disabled).
            return self.scanningActive
        }
    }

    func stopScan() {
        queue.async { [weak self] in
            self?.stopScanInternal(notifyCapabilities: true, emitLost: true)
        }
    }

    func connectControl(transportId: String, sourceHandle: String) {
        queue.async { [weak self] in
            self?.connectControlOnQueue(transportId: transportId, sourceHandle: sourceHandle)
        }
    }

    func writeControl(transportId: String, data: Data) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if let transport = self.transports[transportId] {
                transport.pendingWrites.append(data)
                self.drainCentralWrites(transport)
                return
            }
            if let transport = self.serverTransports[transportId], !transport.closed {
                transport.pendingMessages.append(data)
                self.drainServerTransport(transport)
            }
        }
    }

    func closeControl(transportId: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.transports[transportId] != nil {
                self.closeCentralTransport(transportId: transportId, reason: "cancelled", disconnect: true)
                return
            }
            if let transport = self.serverTransports[transportId] {
                self.closeServerTransport(forCentralID: transport.central.identifier, reason: "cancelled")
            }
        }
    }

    // MARK: Manager lifecycle

    private func ensureCentral() {
        guard centralManager == nil else { return }
        let options: [String: Any] = [
            CBCentralManagerOptionShowPowerAlertKey: false,
            CBCentralManagerOptionRestoreIdentifierKey: "org.localsend.localsend_app.nearby.central",
        ]
        centralManager = CBCentralManager(delegate: self, queue: queue, options: options)
    }

    private func ensurePeripheral() {
        guard peripheralManager == nil else { return }
        let options: [String: Any] = [
            CBPeripheralManagerOptionShowPowerAlertKey: false,
            CBPeripheralManagerOptionRestoreIdentifierKey: "org.localsend.localsend_app.nearby.peripheral",
        ]
        peripheralManager = CBPeripheralManager(delegate: self, queue: queue, options: options)
    }

    // MARK: - Advertising (GATT server)

    private func stopAdvertisingInternal(notify: Bool) {
        advertiseGeneration &+= 1
        advertiseTimer?.cancel()
        advertiseTimer = nil
        advertisingRequested = false
        advertisingActive = false
        if let manager = peripheralManager, manager.isAdvertising {
            manager.stopAdvertising()
        }
        // The GATT service is intentionally kept while central subscriptions
        // are active so an already verified control session is not torn down
        // when the visibility window ends.
        if serverTransports.isEmpty, peripheralState == .poweredOn {
            peripheralManager?.removeAllServices()
            advertisingServiceAdded = false
            descriptorCharacteristic = nil
            controlUpCharacteristic = nil
            controlDownCharacteristic = nil
            descriptorData = nil
        }
        if notify { onCapabilitiesChanged() }
    }

    private func advertiseTimerFired(generation: UInt64) {
        guard generation == advertiseGeneration, advertisingRequested else { return }
        stopAdvertisingInternal(notify: true)
    }

    private func configureAdvertising() {
        guard advertisingRequested, let descriptor = descriptorData else { return }
        guard let manager = peripheralManager, peripheralState == .poweredOn else { return }
        if manager.isAdvertising { manager.stopAdvertising() }
        advertisingActive = false

        // Do not rebuild the service while a remote central is using it.
        if !serverTransports.isEmpty {
            if advertisingServiceAdded {
                manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [NearbyProtocol.serviceUUID]])
            }
            return
        }

        manager.removeAllServices()
        advertisingServiceAdded = false

        let descriptorCharacteristic = CBMutableCharacteristic(
            type: NearbyProtocol.descriptorUUID,
            properties: [.read],
            value: descriptor,
            permissions: [.readable]
        )
        let upCharacteristic = CBMutableCharacteristic(
            type: NearbyProtocol.controlUpUUID,
            properties: [.write],
            value: nil,
            permissions: [.writeable]
        )
        let downCharacteristic = CBMutableCharacteristic(
            type: NearbyProtocol.controlDownUUID,
            properties: [.indicate],
            value: nil,
            permissions: []
        )
        self.descriptorCharacteristic = descriptorCharacteristic
        self.controlUpCharacteristic = upCharacteristic
        self.controlDownCharacteristic = downCharacteristic

        let service = CBMutableService(type: NearbyProtocol.serviceUUID, primary: true)
        service.characteristics = [descriptorCharacteristic, upCharacteristic, downCharacteristic]
        manager.add(service)
        // Advertising starts from `peripheralManager(_:didAdd:error:)` once the
        // service is registered. Payload contains the service UUID only.
    }

    private func handlePeripheralState(_ state: CBManagerState) {
        peripheralState = state
        if state == .poweredOn {
            if advertisingRequested {
                configureAdvertising()
            }
            for transport in Array(serverTransports.values) where transport.awaitingReady {
                transport.awaitingReady = false
                drainServerTransport(transport)
            }
        } else {
            advertisingActive = false
            advertisingServiceAdded = false
            let reason = NearbyBluetoothController.closeReason(for: state)
            for (id, transport) in serverTransports {
                transport.closed = true
                emit(NearbyEvents.controlClosed(transportId: id, reason: reason))
            }
            serverTransports.removeAll()
            serverTransportByCentral.removeAll()
            subscribedCentrals.removeAll()
        }
        onCapabilitiesChanged()
    }

    private func serverTransport(for central: CBCentral) -> GattServerTransport? {
        let id = central.identifier
        if let transportId = serverTransportByCentral[id],
           let existing = serverTransports[transportId], !existing.closed {
            return existing
        }
        guard subscribedCentrals[id] != nil else { return nil }
        let transportId = "ble-gatt-srv-" + UUID().uuidString.lowercased()
        let transport = GattServerTransport(transportId: transportId, central: central)
        serverTransports[transportId] = transport
        serverTransportByCentral[id] = transportId
        emit(NearbyEvents.controlOpened(transportId: transportId))
        return transport
    }

    private func closeServerTransport(forCentralID id: UUID, reason: String?) {
        guard let transportId = serverTransportByCentral.removeValue(forKey: id),
              let transport = serverTransports.removeValue(forKey: transportId) else { return }
        transport.closed = true
        transport.pendingMessages.removeAll()
        transport.currentMessage = nil
        emit(NearbyEvents.controlClosed(transportId: transportId, reason: reason))
    }

    private func drainServerTransport(_ transport: GattServerTransport) {
        guard !transport.closed, !transport.awaitingReady,
              let manager = peripheralManager, peripheralState == .poweredOn,
              let down = controlDownCharacteristic,
              let central = subscribedCentrals[transport.central.identifier] else { return }
        while true {
            if transport.currentMessage == nil {
                var next: Data?
                while !transport.pendingMessages.isEmpty && next == nil {
                    let candidate = transport.pendingMessages.removeFirst()
                    if !candidate.isEmpty { next = candidate }
                }
                guard let message = next else { return }
                transport.currentMessage = message
                transport.currentOffset = 0
            }
            guard let message = transport.currentMessage, transport.currentOffset < message.count else {
                transport.currentMessage = nil
                transport.currentOffset = 0
                continue
            }
            // `maximumUpdateValueLength` is the payload budget of a single
            // indication for this central (ATT header already accounted for).
            let maxLength = max(1, central.maximumUpdateValueLength)
            let end = min(transport.currentOffset + maxLength, message.count)
            let chunk = message.subdata(in: transport.currentOffset..<end)
            let queued = manager.updateValue(chunk, for: down, onSubscribedCentrals: [central])
            if !queued {
                // Transmit queue full: resume from `peripheralManagerIsReady`.
                transport.awaitingReady = true
                return
            }
            transport.currentOffset = end
            if transport.currentOffset >= message.count {
                transport.currentMessage = nil
                transport.currentOffset = 0
            }
        }
    }

    // MARK: - Scanning (GATT client)

    private func stopScanInternal(notifyCapabilities: Bool, emitLost: Bool) {
        scanGeneration &+= 1
        scanTimer?.cancel()
        scanTimer = nil
        scanRequested = false
        scanWantsBle = false
        if scanningActive || centralState == .poweredOn {
            centralManager?.stopScan()
        }
        scanningActive = false

        // Cancel connections opened only for descriptor reads. Connections
        // owned by a control transport are left untouched.
        if let manager = centralManager, centralState == .poweredOn {
            for (id, peripheral) in scanPeripherals where transportIdByPeripheral[id] == nil {
                manager.cancelPeripheralConnection(peripheral)
            }
        }
        scanPeripherals.removeAll()
        scanReadState.removeAll()
        scanReadToken.removeAll()

        if emitLost {
            for id in Array(observedPeripherals.keys) {
                let generation = observedGenerations[id] ?? scanRequestGeneration
                emit(NearbyEvents.observationLost(
                    source: "ble",
                    sourceHandle: id.uuidString,
                    generation: generation
                ))
            }
        }
        observedPeripherals.removeAll()
        observedDescriptors.removeAll()
        observedRSSI.removeAll()
        observedGenerations.removeAll()
        if notifyCapabilities { onCapabilitiesChanged() }
    }

    private func scanTimerFired(generation: UInt64) {
        guard generation == scanGeneration, scanRequested else { return }
        stopScanInternal(notifyCapabilities: true, emitLost: true)
    }

    private func beginScanIfPossible() {
        guard scanRequested, scanWantsBle, centralState == .poweredOn, !scanningActive,
              let manager = centralManager else { return }
        manager.scanForPeripherals(
            withServices: [NearbyProtocol.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        scanningActive = true
    }

    private func finishScanRead(id: UUID, descriptor: Data?) {
        let current = scanRequested && scanWantsBle && scanningActive && scanReadToken[id] == scanGeneration
        scanReadState.removeValue(forKey: id)
        scanReadToken.removeValue(forKey: id)
        let peripheral = scanPeripherals.removeValue(forKey: id)
        if current, let descriptor = descriptor, let valid = NearbyDescriptor(bytes: descriptor) {
            let encoded = valid.encoded()
            observedDescriptors[id] = encoded
            observedGenerations[id] = scanRequestGeneration
            if let peripheral = peripheral {
                observedPeripherals[id] = peripheral
            }
            emit(NearbyEvents.observation(
                source: "ble",
                sourceHandle: id.uuidString,
                descriptor: encoded,
                displayName: nil,
                rssi: observedRSSI[id],
                generation: scanRequestGeneration
            ))
        }
        // Release scan-only connections unless a control transport owns it.
        if transportIdByPeripheral[id] == nil,
           let peripheral = peripheral,
           let manager = centralManager,
           centralState == .poweredOn,
           peripheral.state == .connected {
            manager.cancelPeripheralConnection(peripheral)
        }
    }

    private func isCurrentScanRead(_ id: UUID) -> Bool {
        guard scanRequested, scanWantsBle, scanningActive, scanReadToken[id] == scanGeneration else {
            return false
        }
        return true
    }

    /// Drops a descriptor read that belongs to an expired scan generation and
    /// releases its scan-only connection. Control transports are untouched.
    private func dropStaleScanRead(id: UUID, peripheral: CBPeripheral?) {
        scanReadState.removeValue(forKey: id)
        scanReadToken.removeValue(forKey: id)
        scanPeripherals.removeValue(forKey: id)
        guard transportIdByPeripheral[id] == nil,
              centralState == .poweredOn,
              let peripheral = peripheral,
              peripheral.state == .connected,
              let manager = centralManager else { return }
        manager.cancelPeripheralConnection(peripheral)
    }

    private func handleCentralState(_ state: CBManagerState) {
        centralState = state
        if state == .poweredOn {
            beginScanIfPossible()
        } else {
            if scanningActive {
                centralManager?.stopScan()
                scanningActive = false
            }
            if let manager = centralManager, centralState != .unknown {
                // Connections are dropped by the system when the radio turns
                // off; make sure no scan-only state survives either.
                for (id, peripheral) in scanPeripherals where transportIdByPeripheral[id] == nil {
                    if state == .resetting { manager.cancelPeripheralConnection(peripheral) }
                }
            }
            for id in Array(observedPeripherals.keys) {
                let generation = observedGenerations[id] ?? scanRequestGeneration
                emit(NearbyEvents.observationLost(
                    source: "ble",
                    sourceHandle: id.uuidString,
                    generation: generation
                ))
            }
            observedPeripherals.removeAll()
            observedDescriptors.removeAll()
            observedRSSI.removeAll()
            observedGenerations.removeAll()
            scanPeripherals.removeAll()
            scanReadState.removeAll()
            scanReadToken.removeAll()
            let reason = NearbyBluetoothController.closeReason(for: state)
            let ids = Array(transports.keys)
            for id in ids {
                closeCentralTransport(transportId: id, reason: reason, disconnect: false)
            }
        }
        onCapabilitiesChanged()
    }

    // MARK: - Central control transports

    private func connectControlOnQueue(transportId: String, sourceHandle: String) {
        guard let uuid = UUID(uuidString: sourceHandle) else {
            emit(NearbyEvents.controlClosed(transportId: transportId, reason: "protocolError"))
            return
        }
        ensureCentral()
        guard centralState == .poweredOn else {
            emit(NearbyEvents.controlClosed(
                transportId: transportId,
                reason: NearbyBluetoothController.closeReason(for: centralState)
            ))
            return
        }
        // One control transport per peripheral at a time.
        if let existingId = transportIdByPeripheral[uuid], existingId != transportId {
            closeCentralTransport(transportId: existingId, reason: "cancelled", disconnect: true)
        }
        var peripheral = observedPeripherals[uuid]
        if peripheral == nil {
            peripheral = transports.values.first(where: { $0.peripheral.identifier == uuid })?.peripheral
        }
        if peripheral == nil {
            peripheral = centralManager?.retrievePeripherals(withIdentifiers: [uuid]).first
        }
        guard let target = peripheral else {
            emit(NearbyEvents.controlClosed(transportId: transportId, reason: "timeout"))
            return
        }

        let transport = GattCentralTransport(
            transportId: transportId,
            peripheral: target,
            expectedDescriptor: observedDescriptors[uuid]
        )
        transports[transportId] = transport
        transportIdByPeripheral[uuid] = transportId
        target.delegate = self

        // The scan-only read connection (if any) is taken over by the control transport.
        scanReadState.removeValue(forKey: uuid)
        scanReadToken.removeValue(forKey: uuid)
        scanPeripherals.removeValue(forKey: uuid)

        let timeoutItem = DispatchWorkItem { [weak self, weak transport] in
            guard let self = self, let transport = transport, !transport.opened,
                  self.transports[transportId] === transport else { return }
            self.closeCentralTransport(transportId: transportId, reason: "timeout", disconnect: true)
        }
        transport.timeout = timeoutItem
        queue.asyncAfter(deadline: .now() + .milliseconds(20_000), execute: timeoutItem)

        if target.state == .connected {
            transport.state = .discoveringServices
            target.discoverServices([NearbyProtocol.serviceUUID])
        } else {
            transport.state = .connecting
            centralManager?.connect(target, options: nil)
        }
    }

    private func drainCentralWrites(_ transport: GattCentralTransport) {
        guard transport.opened, !transport.writing, let up = transport.upCharacteristic else { return }
        if transport.chunks.isEmpty {
            var message: Data?
            while !transport.pendingWrites.isEmpty && message == nil {
                let next = transport.pendingWrites.removeFirst()
                if !next.isEmpty { message = next }
            }
            guard let payload = message else { return }
            // Chunk according to the negotiated ATT MTU for writes with response.
            let maxLength = max(1, transport.peripheral.maximumWriteValueLength(for: .withResponse))
            var chunks: [Data] = []
            var offset = 0
            while offset < payload.count {
                let end = min(offset + maxLength, payload.count)
                chunks.append(payload.subdata(in: offset..<end))
                offset = end
            }
            transport.chunks = chunks
            transport.chunkIndex = 0
        }
        guard transport.chunkIndex < transport.chunks.count else {
            transport.chunks.removeAll()
            transport.chunkIndex = 0
            return
        }
        transport.writing = true
        transport.peripheral.writeValue(
            transport.chunks[transport.chunkIndex],
            for: up,
            type: .withResponse
        )
    }

    private func closeCentralTransport(transportId: String, reason: String?, disconnect: Bool) {
        guard let transport = transports.removeValue(forKey: transportId) else { return }
        transport.state = .closed
        transport.timeout?.cancel()
        transport.timeout = nil
        transport.pendingWrites.removeAll()
        transport.chunks.removeAll()
        transport.writing = false

        let pid = transport.peripheral.identifier
        if transportIdByPeripheral[pid] == transportId {
            transportIdByPeripheral.removeValue(forKey: pid)
        }
        if scanReadState[pid] == nil {
            transport.peripheral.delegate = nil
        }
        if disconnect, centralState == .poweredOn {
            centralManager?.cancelPeripheralConnection(transport.peripheral)
        }

        // Drop per-connection cache and let the coordinator know the BLE
        // observation is gone.
        observedDescriptors.removeValue(forKey: pid)
        observedRSSI.removeValue(forKey: pid)
        if observedPeripherals.removeValue(forKey: pid) != nil {
            let generation = observedGenerations.removeValue(forKey: pid) ?? scanRequestGeneration
            emit(NearbyEvents.observationLost(
                source: "ble",
                sourceHandle: pid.uuidString,
                generation: generation
            ))
        } else {
            observedGenerations.removeValue(forKey: pid)
        }
        emit(NearbyEvents.controlClosed(transportId: transportId, reason: reason))
    }

    private static func closeReason(for state: CBManagerState) -> String {
        switch state {
        case .unauthorized:
            return "permissionDenied"
        case .unsupported:
            return "unsupported"
        case .poweredOff, .resetting, .unknown:
            return "disabled"
        case .poweredOn:
            return "cancelled"
        @unknown default:
            return "linkFailed"
        }
    }

    static func unavailabilityReason(for state: CBManagerState) -> String? {
        switch state {
        case .poweredOn:
            return nil
        case .unauthorized:
            return "permissionDenied"
        case .unsupported:
            return "unsupported"
        case .poweredOff, .resetting, .unknown:
            return "disabled"
        @unknown default:
            return "unsupported"
        }
    }
}

// MARK: - Central manager delegate

extension NearbyBluetoothController: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        handleCentralState(central.state)
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] {
            restoredPeripherals = peripherals
            for peripheral in peripherals {
                peripheral.delegate = self
            }
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard scanRequested, scanWantsBle, scanningActive else { return }
        let id = peripheral.identifier
        observedRSSI[id] = RSSI.intValue

        // Already observed in this window.
        if observedPeripherals[id] != nil && observedDescriptors[id] != nil { return }
        // A descriptor read is already running for this peripheral.
        if scanReadState[id] != nil { return }
        // Ignore advertisements that explicitly list services without ours
        // (the scan filter normally guarantees this).
        if let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID],
           !services.contains(NearbyProtocol.serviceUUID) {
            return
        }

        peripheral.delegate = self
        scanPeripherals[id] = peripheral
        scanReadToken[id] = scanGeneration
        if peripheral.state == .connected {
            scanReadState[id] = .discoveringServices
            peripheral.discoverServices([NearbyProtocol.serviceUUID])
        } else {
            scanReadState[id] = .connecting
            central.connect(peripheral, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let id = peripheral.identifier
        peripheral.delegate = self
        if let transportId = transportIdByPeripheral[id],
           let transport = transports[transportId],
           transport.state == .connecting {
            transport.state = .discoveringServices
            peripheral.discoverServices([NearbyProtocol.serviceUUID])
            return
        }
        guard isCurrentScanRead(id), scanReadState[id] == .connecting else {
            dropStaleScanRead(id: id, peripheral: peripheral)
            return
        }
        scanReadState[id] = .discoveringServices
        peripheral.discoverServices([NearbyProtocol.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        scanReadState.removeValue(forKey: id)
        scanReadToken.removeValue(forKey: id)
        scanPeripherals.removeValue(forKey: id)
        if let transportId = transportIdByPeripheral[id] {
            closeCentralTransport(transportId: transportId, reason: "linkFailed", disconnect: false)
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        let transportId = transportIdByPeripheral[id]
        scanReadState.removeValue(forKey: id)
        scanReadToken.removeValue(forKey: id)
        scanPeripherals.removeValue(forKey: id)
        if let transportId = transportId {
            closeCentralTransport(
                transportId: transportId,
                reason: error == nil ? "cancelled" : "linkFailed",
                disconnect: false
            )
        }
    }
}

// MARK: - Peripheral delegate (GATT client)

extension NearbyBluetoothController: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let id = peripheral.identifier

        if let transportId = transportIdByPeripheral[id],
           let transport = transports[transportId],
           transport.state == .discoveringServices {
            if error != nil {
                closeCentralTransport(transportId: transportId, reason: "linkFailed", disconnect: true)
                return
            }
            guard let service = peripheral.services?.first(where: { $0.uuid == NearbyProtocol.serviceUUID }) else {
                closeCentralTransport(transportId: transportId, reason: "protocolError", disconnect: true)
                return
            }
            transport.state = .discoveringCharacteristics
            peripheral.discoverCharacteristics(
                [NearbyProtocol.descriptorUUID, NearbyProtocol.controlUpUUID, NearbyProtocol.controlDownUUID],
                for: service
            )
            return
        }

        guard isCurrentScanRead(id), scanReadState[id] == .discoveringServices else {
            if scanReadState[id] != nil {
                dropStaleScanRead(id: id, peripheral: peripheral)
            }
            return
        }
        if error != nil {
            finishScanRead(id: id, descriptor: nil)
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == NearbyProtocol.serviceUUID }) else {
            finishScanRead(id: id, descriptor: nil)
            return
        }
        scanReadState[id] = .discoveringCharacteristics
        peripheral.discoverCharacteristics([NearbyProtocol.descriptorUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let id = peripheral.identifier

        if let transportId = transportIdByPeripheral[id],
           let transport = transports[transportId],
           transport.state == .discoveringCharacteristics {
            if error != nil {
                closeCentralTransport(transportId: transportId, reason: "linkFailed", disconnect: true)
                return
            }
            let characteristics = service.characteristics ?? []
            guard let up = characteristics.first(where: { $0.uuid == NearbyProtocol.controlUpUUID }),
                  let down = characteristics.first(where: { $0.uuid == NearbyProtocol.controlDownUUID }),
                  let descriptor = characteristics.first(where: { $0.uuid == NearbyProtocol.descriptorUUID }) else {
                closeCentralTransport(transportId: transportId, reason: "protocolError", disconnect: true)
                return
            }
            transport.upCharacteristic = up
            transport.downCharacteristic = down
            transport.descriptorCharacteristic = descriptor
            transport.state = .readingDescriptor
            // Read (and validate) the rendezvous descriptor before subscribing.
            peripheral.readValue(for: descriptor)
            return
        }

        guard isCurrentScanRead(id), scanReadState[id] == .discoveringCharacteristics else {
            if scanReadState[id] != nil {
                dropStaleScanRead(id: id, peripheral: peripheral)
            }
            return
        }
        if error != nil {
            finishScanRead(id: id, descriptor: nil)
            return
        }
        guard let descriptor = service.characteristics?.first(where: { $0.uuid == NearbyProtocol.descriptorUUID }) else {
            finishScanRead(id: id, descriptor: nil)
            return
        }
        scanReadState[id] = .readingDescriptor
        peripheral.readValue(for: descriptor)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let id = peripheral.identifier

        if characteristic.uuid == NearbyProtocol.descriptorUUID {
            if let transportId = transportIdByPeripheral[id], let transport = transports[transportId] {
                guard transport.state == .readingDescriptor else { return }
                guard error == nil,
                      let value = characteristic.value,
                      let descriptor = NearbyDescriptor(bytes: value) else {
                    closeCentralTransport(transportId: transportId, reason: "protocolError", disconnect: true)
                    return
                }
                // The descriptor observed during scanning must not change
                // between selection and the control connection.
                if let expected = transport.expectedDescriptor, expected != descriptor.encoded() {
                    closeCentralTransport(transportId: transportId, reason: "protocolError", disconnect: true)
                    return
                }
                guard let down = transport.downCharacteristic else {
                    closeCentralTransport(transportId: transportId, reason: "protocolError", disconnect: true)
                    return
                }
                transport.state = .subscribing
                peripheral.setNotifyValue(true, for: down)
                return
            }
            guard isCurrentScanRead(id), scanReadState[id] == .readingDescriptor else {
                if scanReadState[id] != nil {
                    dropStaleScanRead(id: id, peripheral: peripheral)
                }
                return
            }
            if error != nil {
                finishScanRead(id: id, descriptor: nil)
            } else {
                finishScanRead(id: id, descriptor: characteristic.value)
            }
            return
        }

        if characteristic.uuid == NearbyProtocol.controlDownUUID {
            guard let transportId = transportIdByPeripheral[id],
                  let transport = transports[transportId],
                  transport.opened,
                  transport.downCharacteristic === characteristic else { return }
            if error != nil {
                closeCentralTransport(transportId: transportId, reason: "linkFailed", disconnect: true)
                return
            }
            if let value = characteristic.value, !value.isEmpty {
                emit(NearbyEvents.controlBytes(transportId: transportId, data: value))
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let id = peripheral.identifier
        guard characteristic.uuid == NearbyProtocol.controlUpUUID,
              let transportId = transportIdByPeripheral[id],
              let transport = transports[transportId] else { return }
        if error != nil {
            // A failed write terminates the stream; remaining bytes are dropped.
            closeCentralTransport(transportId: transportId, reason: "linkFailed", disconnect: true)
            return
        }
        transport.writing = false
        transport.chunkIndex += 1
        if transport.chunkIndex >= transport.chunks.count {
            transport.chunks.removeAll()
            transport.chunkIndex = 0
        }
        drainCentralWrites(transport)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let id = peripheral.identifier
        guard characteristic.uuid == NearbyProtocol.controlDownUUID,
              let transportId = transportIdByPeripheral[id],
              let transport = transports[transportId] else { return }
        if error != nil {
            closeCentralTransport(transportId: transportId, reason: "linkFailed", disconnect: true)
            return
        }
        guard characteristic.isNotifying else {
            closeCentralTransport(transportId: transportId, reason: "linkFailed", disconnect: true)
            return
        }
        guard transport.state == .subscribing, !transport.opened else { return }
        transport.state = .ready
        transport.opened = true
        transport.timeout?.cancel()
        transport.timeout = nil
        emit(NearbyEvents.controlOpened(transportId: transportId))
        drainCentralWrites(transport)
    }
}

// MARK: - Peripheral manager delegate (GATT server + advertiser)

extension NearbyBluetoothController: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        handlePeripheralState(peripheral.state)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        if let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] {
            restoredServices = services
            for service in services where service.uuid == NearbyProtocol.serviceUUID {
                for characteristic in service.characteristics ?? [] {
                    guard let mutable = characteristic as? CBMutableCharacteristic else { continue }
                    switch mutable.uuid {
                    case NearbyProtocol.descriptorUUID:
                        descriptorCharacteristic = mutable
                    case NearbyProtocol.controlUpUUID:
                        controlUpCharacteristic = mutable
                    case NearbyProtocol.controlDownUUID:
                        controlDownCharacteristic = mutable
                    default:
                        break
                    }
                }
            }
            if !services.isEmpty {
                advertisingServiceAdded = true
            }
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard service.uuid == NearbyProtocol.serviceUUID else { return }
        if error != nil {
            advertisingRequested = false
            advertisingActive = false
            advertisingServiceAdded = false
            emit(NearbyEvents.error(code: "advertiseFailed", message: nil))
            onCapabilitiesChanged()
            return
        }
        advertisingServiceAdded = true
        guard advertisingRequested, peripheralState == .poweredOn else { return }
        // Only the service UUID is advertised: background advertising on iOS
        // restricts local name and manufacturer data, so discovery must not
        // depend on anything else.
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [NearbyProtocol.serviceUUID]])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if error != nil {
            advertisingActive = false
            emit(NearbyEvents.error(code: "advertiseFailed", message: nil))
            onCapabilitiesChanged()
            return
        }
        advertisingActive = true
        onCapabilitiesChanged()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == NearbyProtocol.descriptorUUID else {
            peripheral.respond(to: request, withResult: .readNotPermitted)
            return
        }
        let stored: Data?
        // Prefer the descriptor of the current advertising window so a rid
        // rotation is visible to new readers even while the GATT service is
        // kept alive for an existing control subscription.
        if let current = descriptorData, current.count == NearbyProtocol.descriptorLength {
            stored = current
        } else if let existing = request.characteristic.value as? Data {
            stored = existing
        } else {
            stored = nil
        }
        guard let value = stored, request.offset >= 0, request.offset <= value.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = value.subdata(in: request.offset..<value.count)
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        let central = first.central
        let centralID = central.identifier

        guard requests.allSatisfy({ $0.characteristic.uuid == NearbyProtocol.controlUpUUID }) else {
            peripheral.respond(to: first, withResult: .writeNotPermitted)
            return
        }
        // Control messages are accepted only after indications were subscribed.
        guard subscribedCentrals[centralID] != nil,
              let transport = serverTransport(for: central) else {
            peripheral.respond(to: first, withResult: .writeNotPermitted)
            return
        }

        // A batch may contain a prepared (long) write split by offset.
        let sorted = requests.sorted { $0.offset < $1.offset }
        var total = 0
        for request in sorted {
            guard request.offset >= 0, let value = request.value else {
                peripheral.respond(to: first, withResult: .invalidAttributeValueLength)
                return
            }
            total = max(total, request.offset + value.count)
        }
        guard total > 0, total <= 64 * 1024 else {
            peripheral.respond(to: first, withResult: .invalidAttributeValueLength)
            return
        }
        var assembled = Data(count: total)
        for request in sorted {
            guard let value = request.value else { continue }
            let start = request.offset
            assembled.replaceSubrange(start..<(start + value.count), with: value)
        }
        // A response applies to the whole batch: respond to the first request.
        peripheral.respond(to: first, withResult: .success)
        if !transport.closed {
            emit(NearbyEvents.controlBytes(transportId: transport.transportId, data: assembled))
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == NearbyProtocol.controlDownUUID else { return }
        subscribedCentrals[central.identifier] = central
        _ = serverTransport(for: central)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard characteristic.uuid == NearbyProtocol.controlDownUUID else { return }
        subscribedCentrals.removeValue(forKey: central.identifier)
        closeServerTransport(forCentralID: central.identifier, reason: "cancelled")
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        for transport in Array(serverTransports.values) where transport.awaitingReady {
            transport.awaitingReady = false
            drainServerTransport(transport)
        }
    }
}

// MARK: - Private state

private enum ScanReadState: Equatable {
    case connecting
    case discoveringServices
    case discoveringCharacteristics
    case readingDescriptor
}

private enum GattCentralState: Equatable {
    case connecting
    case discoveringServices
    case discoveringCharacteristics
    case readingDescriptor
    case subscribing
    case ready
    case closed
}

private final class GattCentralTransport {
    let transportId: String
    let peripheral: CBPeripheral
    let expectedDescriptor: Data?
    var state: GattCentralState = .connecting
    var upCharacteristic: CBCharacteristic?
    var downCharacteristic: CBCharacteristic?
    var descriptorCharacteristic: CBCharacteristic?
    var opened = false
    var pendingWrites: [Data] = []
    var chunks: [Data] = []
    var chunkIndex = 0
    var writing = false
    var timeout: DispatchWorkItem?

    init(transportId: String, peripheral: CBPeripheral, expectedDescriptor: Data?) {
        self.transportId = transportId
        self.peripheral = peripheral
        self.expectedDescriptor = expectedDescriptor
    }
}

private final class GattServerTransport {
    let transportId: String
    let central: CBCentral
    var pendingMessages: [Data] = []
    var currentMessage: Data?
    var currentOffset = 0
    var awaitingReady = false
    var closed = false

    init(transportId: String, central: CBCentral) {
        self.transportId = transportId
        self.central = central
    }
}
