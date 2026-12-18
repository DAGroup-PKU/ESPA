// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(iOS)
@preconcurrency import CoreBluetooth
import DAPACore
import Foundation
import Network

/// Exposes the BLE channel to URLSession as loopback TCP. The session verifies the Mac's TLS
/// identity over the complete tunnel, including when a nearby device advertises our service UUID.
@MainActor
final class NearbyBluetoothClient: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private struct PendingConnection {
        let id: UUID
        let connection: NWConnection
        var attempts = 0
        var expired = false
    }

    private var fingerprint: String?
    private var central: CBCentralManager?
    private var centralWasPoweredOn = false
    private var peripheral: CBPeripheral?
    private var listener: NWListener?
    private var localURL: URL?
    private var psm: CBL2CAPPSM?
    private var waiting: [PendingConnection] = []
    private var opening: PendingConnection?
    private var relays: [UUID: NearbyBluetoothRelay] = [:]
    private let clock = ContinuousClock()
    private var peerRetry = [UUID: ContinuousClock.Instant]()

    func endpoint(fingerprint: String) async throws -> URL {
        if self.fingerprint != fingerprint { stop() }
        self.fingerprint = fingerprint
        if listener == nil {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: parameters)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        if let port = listener.port { self.localURL = URL(string: "https://127.0.0.1:\(port.rawValue)") }
                    case .failed, .cancelled: self.stop()
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.listener === listener else {
                        connection.cancel()
                        return
                    }
                    self.accept(connection)
                }
            }
            self.listener = listener
            listener.start(queue: .main)
        }
        for _ in 0..<20 {
            if let localURL { return localURL }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw URLError(.cannotConnectToHost)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        localURL = nil
        fingerprint = nil
        peerRetry.removeAll()
        retireCentral()
    }

    private func retireCentral() {
        let retired = central
        central = nil
        centralWasPoweredOn = false
        retired?.delegate = nil
        if let retired, retired.state == .poweredOn {
            retired.stopScan()
            if let peripheral { retired.cancelPeripheralConnection(peripheral) }
        }
        cancelWaiting()
        clearPeer(retryUnsentOpening: false)
    }

    private func cancelWaiting() {
        for pending in waiting { pending.connection.cancel() }
        waiting.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        let openingCount = opening == nil ? 0 : 1
        guard waiting.count + relays.count + openingCount < 12 else { connection.cancel(); return }
        if let state = central?.state, [.unauthorized, .unsupported, .poweredOff].contains(state) {
            connection.cancel()
            return
        }
        let id = UUID()
        waiting.append(PendingConnection(id: id, connection: connection))
        if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
        proceed()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self else { return }
            if let index = waiting.firstIndex(where: { $0.id == id }) {
                waiting.remove(at: index).connection.cancel()
                if waiting.isEmpty, psm == nil, let central, central.state == .poweredOn {
                    central.stopScan()
                    if relays.isEmpty, let peripheral { disconnectPeer(peripheral) }
                }
            } else if opening?.id == id {
                opening?.expired = true
                opening?.connection.cancel()
                // The outstanding callback still belongs to this socket. Healthy relays can keep running.
                if relays.isEmpty, let peripheral { disconnectPeer(peripheral) }
            }
        }
    }

    private func proceed() {
        guard let central, central.state == .poweredOn else { return }
        centralWasPoweredOn = true
        guard !waiting.isEmpty else { return }
        if let peripheral, peripheral.state == .connected, let psm, opening == nil {
            var pending = waiting.removeFirst()
            pending.attempts += 1
            opening = pending
            peripheral.openL2CAPChannel(psm)
        } else if peripheral == nil, !central.isScanning {
            central.scanForPeripherals(withServices: [NearbyBluetooth.serviceID],
                                      options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard self.central === central else { return }
        if central.state == .poweredOn {
            proceed()
        } else if centralWasPoweredOn {
            // Core Bluetooth drops connections on state loss. A new request gets a fresh manager.
            retireCentral()
        } else if [.unauthorized, .unsupported, .poweredOff].contains(central.state) {
            cancelWaiting()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.central === central, central.state == .poweredOn,
              self.peripheral == nil, !waiting.isEmpty else { return }
        let now = clock.now
        peerRetry = peerRetry.filter { $0.value > now }
        guard peerRetry[peripheral.identifier] == nil else { return }
        self.peripheral = peripheral
        central.stopScan()
        peripheral.delegate = self
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.central === central, isCurrentPeer(peripheral) else { return }
        peripheral.discoverServices([NearbyBluetooth.serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        guard self.central === central, isCurrentPeer(peripheral) else { return }
        peerRetry[peripheral.identifier] = clock.now.advanced(by: .seconds(2))
        clearPeer(retryUnsentOpening: true)
        proceed()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        guard self.central === central, isCurrentPeer(peripheral) else { return }
        clearPeer(retryUnsentOpening: true)
        proceed()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard isCurrentPeer(peripheral) else { return }
        guard error == nil else { deferPeer(peripheral); return }
        guard let service = peripheral.services?.first(where: { $0.uuid == NearbyBluetooth.serviceID })
        else { deferPeer(peripheral, retryAfter: .seconds(30)); return }
        peripheral.discoverCharacteristics([NearbyBluetooth.endpointID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        guard isCurrentPeer(peripheral) else { return }
        guard error == nil else { deferPeer(peripheral); return }
        guard let endpoint = service.characteristics?.first(where: { $0.uuid == NearbyBluetooth.endpointID })
        else { deferPeer(peripheral, retryAfter: .seconds(30)); return }
        peripheral.readValue(for: endpoint)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard isCurrentPeer(peripheral), characteristic.uuid == NearbyBluetooth.endpointID else { return }
        guard error == nil, let value = characteristic.value else { deferPeer(peripheral); return }
        guard value.count == 34, value.prefix(32).map({ String(format: "%02x", $0) }).joined() == fingerprint else {
            deferPeer(peripheral, retryAfter: .seconds(30))
            return
        }
        let port = UInt16(value[value.startIndex + 32]) << 8 | UInt16(value[value.startIndex + 33])
        guard port > 0 else { deferPeer(peripheral); return }
        psm = port
        proceed()
    }

    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: (any Error)?) {
        guard isCurrentPeer(peripheral), let pending = opening else {
            channel?.inputStream?.close()
            channel?.outputStream?.close()
            return
        }
        opening = nil
        if !pending.expired, error == nil, let channel,
           let relay = NearbyBluetoothRelay(network: pending.connection, channel: channel, onClose: { [weak self] in
                self?.relayClosed(pending.id)
            }) {
            relays[pending.id] = relay
            relay.start()
        } else {
            channel?.inputStream?.close()
            channel?.outputStream?.close()
            if relays.isEmpty {
                // No TLS bytes have been forwarded. Reuse the untouched socket for one fresh channel attempt.
                if !pending.expired, pending.attempts == 1 { waiting.insert(pending, at: 0) }
                else { pending.connection.cancel() }
                disconnectPeer(peripheral)
                return
            }
            pending.connection.cancel()
        }
        proceed()
    }

    private func relayClosed(_ id: UUID) {
        relays.removeValue(forKey: id)
        if relays.isEmpty, opening?.expired == true, let peripheral {
            disconnectPeer(peripheral)
        }
    }

    private func disconnectPeer(_ peripheral: CBPeripheral) {
        guard isCurrentPeer(peripheral) else { return }
        psm = nil
        central?.cancelPeripheralConnection(peripheral)
    }

    private func isCurrentPeer(_ peripheral: CBPeripheral) -> Bool {
        self.peripheral === peripheral && central?.state == .poweredOn
    }

    private func clearPeer(retryUnsentOpening: Bool) {
        peripheral?.delegate = nil
        peripheral = nil
        psm = nil
        if let pending = opening {
            if retryUnsentOpening, !pending.expired, pending.attempts == 1 { waiting.insert(pending, at: 0) }
            else { pending.connection.cancel() }
        }
        opening = nil
        let active = Array(relays.values)
        for relay in active { relay.stop() }
    }

    private func deferPeer(_ peripheral: CBPeripheral, retryAfter delay: Duration = .seconds(2)) {
        // A transient discovery failure must not permanently exclude the paired Mac.
        peerRetry[peripheral.identifier] = clock.now.advanced(by: delay)
        disconnectPeer(peripheral)
    }
}
#endif
