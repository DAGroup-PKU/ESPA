// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
@preconcurrency import CoreBluetooth
import Foundation
import Network

public enum NearbyBluetooth {
    public static let serviceID = CBUUID(string: "CEB03034-8B7A-48F3-BC34-F2D9CF705B6A")
    public static let endpointID = CBUUID(string: "74903E72-2146-4C2F-A1E2-DE3CA29009CD")
}

/// Carries a full-duplex TLS stream. Only the endpoints interpret the TLS records.
@MainActor
public final class NearbyBluetoothRelay: NSObject, @preconcurrency StreamDelegate {
    private let network: NWConnection
    private let channel: CBL2CAPChannel
    private let input: InputStream
    private let output: OutputStream
    private let onClose: @MainActor () -> Void
    private var pending = Data()
    private var offset = 0
    private var writingToNetwork = false
    private var networkReady = false
    private var networkEnded = false
    private var stopped = false

    public init?(network: NWConnection, channel: CBL2CAPChannel, onClose: @escaping @MainActor () -> Void) {
        guard let input = channel.inputStream, let output = channel.outputStream else { return nil }
        self.input = input
        self.output = output
        self.network = network
        self.channel = channel
        self.onClose = onClose
    }

    public func start() {
        for stream: Stream in [input, output] {
            stream.delegate = self
            stream.schedule(in: .main, forMode: .common)
            stream.open()
        }
        network.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.handleNetworkState(state) }
        }
        network.start(queue: .main)
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        for stream: Stream in [input, output] {
            stream.delegate = nil
            stream.remove(from: .main, forMode: .common)
            stream.close()
        }
        network.cancel()
        onClose()
    }

    public func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        if eventCode.contains(.errorOccurred) || eventCode.contains(.endEncountered) {
            stop()
        } else {
            if eventCode.contains(.hasBytesAvailable) { readBluetooth() }
            if eventCode.contains(.hasSpaceAvailable) { writeBluetooth() }
        }
    }

    private func handleNetworkState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            networkReady = true
            readNetwork()
            readBluetooth()
        case .failed, .cancelled: stop()
        default: break
        }
    }

    private func readBluetooth() {
        guard networkReady, !stopped, !writingToNetwork, input.hasBytesAvailable else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let size = input.read(&buffer, maxLength: buffer.count)
        guard size > 0 else { stop(); return }
        writingToNetwork = true
        network.send(content: Data(buffer.prefix(size)), completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.writingToNetwork = false
                if error != nil { self.stop() }
                else { self.readBluetooth() }
            }
        })
    }

    private func readNetwork() {
        guard !stopped, !networkEnded else { return }
        network.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if error != nil { self.stop(); return }
                if data?.isEmpty != false, !complete {
                    self.readNetwork()
                    return
                }
                self.pending = data ?? Data()
                self.offset = 0
                self.networkEnded = complete
                self.writeBluetooth()
            }
        }
    }

    private func writeBluetooth() {
        guard !stopped else { return }
        while offset < pending.count, output.hasSpaceAvailable {
            let count = pending.withUnsafeBytes { pointer -> Int in
                guard let start = pointer.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return output.write(start.advanced(by: offset), maxLength: pending.count - offset)
            }
            guard count >= 0 else { stop(); return }
            guard count > 0 else { return }
            offset += count
        }
        if !pending.isEmpty, offset == pending.count {
            pending = Data()
            if !networkEnded { readNetwork() }
        }
        if networkEnded, pending.isEmpty { stop() }
    }
}
