// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
@preconcurrency import CoreBluetooth
import DAPACore
import Foundation
import Network
import Observation

@MainActor
@Observable
final class NearbyBluetoothHost: NSObject, @preconcurrency CBPeripheralManagerDelegate {
    static let shared = NearbyBluetoothHost()
    private(set) var status = "蓝牙未开启"
    private(set) var enabled = false
    private var manager: CBPeripheralManager?
    private var fingerprint: Data?
    private var psm: CBL2CAPPSM?
    private var relays: [UUID: NearbyBluetoothRelay] = [:]

    func start(fingerprint hex: String) {
        var remaining = hex[...]
        var pin = Data()
        while !remaining.isEmpty {
            guard let byte = UInt8(remaining.prefix(2), radix: 16) else { return }
            pin.append(byte)
            remaining = remaining.dropFirst(2)
        }
        guard pin.count == 32 else { return }
        if manager != nil {
            if fingerprint == pin { return }
            stop()
        }
        enabled = true
        fingerprint = pin
        status = "正在准备蓝牙"
        manager = CBPeripheralManager(delegate: self, queue: .main)
    }

    func stop() {
        enabled = false
        status = "蓝牙未开启"
        tearDownChannels()
        manager?.delegate = nil
        manager = nil
    }

    private func tearDownChannels() {
        if manager?.state == .poweredOn {
            manager?.stopAdvertising()
            manager?.removeAllServices()
            if let psm { manager?.unpublishL2CAPChannel(psm) }
        }
        self.psm = nil
        let active = Array(relays.values)
        for relay in active { relay.stop() }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === manager else { return }
        switch peripheral.state {
        case .poweredOn:
            // The end-to-end TLS session already authenticates and encrypts the entire channel.
            peripheral.publishL2CAPChannel(withEncryption: false)
        case .unauthorized:
            tearDownChannels()
            status = "请在系统设置中允许 ESPA 配对使用蓝牙"
        case .unsupported:
            tearDownChannels()
            status = "此 Mac 无法作为低功耗蓝牙主机"
        default:
            tearDownChannels()
            status = "等待此 Mac 打开蓝牙"
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didPublishL2CAPChannel psm: CBL2CAPPSM,
                           error: (any Error)?) {
        guard peripheral === manager, let fingerprint else { return }
        guard error == nil, psm != 0 else { status = "蓝牙频道启动失败"; return }
        self.psm = psm
        var endpoint = fingerprint
        endpoint.append(UInt8(psm >> 8))
        endpoint.append(UInt8(psm & 0xff))
        let characteristic = CBMutableCharacteristic(type: NearbyBluetooth.endpointID,
            properties: [.read], value: endpoint, permissions: [.readable])
        let service = CBMutableService(type: NearbyBluetooth.serviceID, primary: true)
        service.characteristics = [characteristic]
        peripheral.add(service)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: (any Error)?) {
        guard peripheral === manager, service.uuid == NearbyBluetooth.serviceID else { return }
        guard error == nil else { status = "蓝牙服务发布失败"; return }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [NearbyBluetooth.serviceID]])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: (any Error)?) {
        guard peripheral === manager else { return }
        status = error == nil ? "蓝牙已开启" : "蓝牙广播启动失败"
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: (any Error)?) {
        guard let channel else { return }
        guard peripheral === manager, error == nil, relays.count < 12,
              let port = NWEndpoint.Port(rawValue: UInt16(NearbyInvitation.port)) else {
            channel.inputStream?.close()
            channel.outputStream?.close()
            return
        }
        let id = UUID()
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let relay = NearbyBluetoothRelay(network: connection, channel: channel, onClose: { [weak self] in
            self?.relays.removeValue(forKey: id)
        })
        guard let relay else { connection.cancel(); return }
        relays[id] = relay
        relay.start()
    }
}
