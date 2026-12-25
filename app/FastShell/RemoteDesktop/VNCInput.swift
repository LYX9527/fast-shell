import Foundation
import Network

struct VNCPixel: Equatable { let x: UInt16, y: UInt16 }

@MainActor
final class VNCInput {
    private enum Packet {
        case key(UInt32, Bool)
        case pointer(VNCPixel, UInt8, motion: Bool)
        case cutText(Data)
    }

    private let connection: NWConnection
    private var pending: [Packet] = []
    private var sending = false
    private var finishing = false
    private var closed = false
    private var maxCoordinate = VNCPixel(x: 0, y: 0)
    private var lastPointer: VNCPixel?
    private var keys: [UInt16: UInt32] = [:]
    private(set) var buttons: UInt8 = 0

    init(connection: NWConnection) { self.connection = connection }

    func resize(width: Int, height: Int) {
        maxCoordinate = VNCPixel(x: UInt16(width - 1), y: UInt16(height - 1))
    }

    func keyDown(code: UInt16, symbol: UInt32, isRepeat: Bool = false) {
        if let held = keys[code] {
            if isRepeat { enqueue(.key(held, true)) }
        } else if !isRepeat && !finishing && !closed {
            // Keysyms, not physical key codes, identify keys on the wire.
            if !keys.values.contains(symbol) { enqueue(.key(symbol, true)) }
            keys[code] = symbol
        }
    }

    @discardableResult
    func keyUp(code: UInt16) -> Bool {
        guard let symbol = keys.removeValue(forKey: code) else { return false }
        if !keys.values.contains(symbol) { enqueue(.key(symbol, false)) }
        return true
    }

    func move(to point: VNCPixel) {
        guard point != lastPointer else { return }
        lastPointer = point
        enqueue(.pointer(point, buttons, motion: true))
    }

    func button(_ mask: UInt8, down: Bool, at point: VNCPixel) {
        let next = down ? buttons | mask : buttons & ~mask
        guard next != buttons else { return }
        buttons = next
        lastPointer = point
        enqueue(.pointer(point, buttons, motion: false))
    }

    func scroll(_ mask: UInt8, at point: VNCPixel) {
        lastPointer = point
        enqueue(.pointer(point, buttons | mask, motion: false))
        enqueue(.pointer(point, buttons, motion: false))
    }

    func sendCutText(_ text: String) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let bytes = Data(normalized.utf8.prefix(256 * 1024))
        guard !bytes.isEmpty else { return }
        enqueue(.cutText(bytes))
    }

    func releaseAll() {
        // Release ordinary keys before modifiers so remote shortcuts aren't left half-held.
        func order(_ symbol: UInt32) -> (Int, UInt32) { ((0xffe1...0xffee).contains(symbol) ? 1 : 0, symbol) }
        for symbol in Set(keys.values).sorted(by: { order($0) < order($1) }) {
            enqueue(.key(symbol, false))
        }
        keys.removeAll()
        if buttons != 0, let lastPointer {
            buttons = 0
            enqueue(.pointer(lastPointer, 0, motion: false))
        }
        lastPointer = nil
    }

    func finish(worker: Task<Void, Never>?) {
        guard !finishing else { return }
        releaseAll()
        finishing = true
        if !sending && pending.isEmpty {
            close()
            worker?.cancel()
        } else {
            // Give releases a short chance to drain, but never keep an old socket
            // or its waiting reader alive indefinitely after the workbench closes.
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                close()
                worker?.cancel()
            }
        }
    }

    private func enqueue(_ packet: Packet) {
        guard !finishing, !closed else { return }
        if case .pointer(_, _, motion: true) = packet, case .pointer(_, _, motion: true)? = pending.last {
            pending[pending.count - 1] = packet
        } else {
            guard pending.count < 512 else { close(); return }
            pending.append(packet)
        }
        flush()
    }

    private func flush() {
        guard !closed, !sending else { return }
        guard !pending.isEmpty else { if finishing { close() }; return }
        var data = Data()
        data.reserveCapacity(8 * pending.count)
        for packet in pending {
            switch packet {
            case .key(let symbol, let down):
                data.append(contentsOf: [4, down ? 1 : 0, 0, 0])
                data.rfbAppend(symbol)
            case .pointer(let point, let mask, _):
                data.append(contentsOf: [5, mask])
                data.rfbAppend(min(point.x, maxCoordinate.x))
                data.rfbAppend(min(point.y, maxCoordinate.y))
            case .cutText(let textBytes):
                data.append(contentsOf: [6, 0, 0, 0])
                data.rfbAppend(UInt32(textBytes.count))
                data.append(textBytes)
            }
        }
        pending.removeAll(keepingCapacity: true)
        sending = true
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.sending = false
                if error != nil { self.close() }
                else { self.flush() }
            }
        })
    }

    private func close() {
        guard !closed else { return }
        closed = true
        pending.removeAll()
        connection.cancel()
    }
}
