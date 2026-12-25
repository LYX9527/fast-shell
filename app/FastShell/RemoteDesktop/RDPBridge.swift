import CoreGraphics
import FastShellCore
import Foundation

// All FFI calls except destruction happen on the main actor. The handle is moved to the
// retirement queue only after being removed from the model, and never used by Swift again.
struct RDPHandle: @unchecked Sendable {
    let pointer: OpaquePointer

    init?(profile: RDPProfile, password: String, connectHost: String? = nil, connectPort: UInt16? = nil,
          tlsServerName: String? = nil) {
        let targetHost = connectHost ?? profile.host
        let targetPort = connectPort ?? profile.port
        let effectiveSNI: String? = {
            if let explicit = tlsServerName?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let connectHost, connectHost != profile.host, !profile.host.isEmpty {
                return profile.host
            }
            return nil
        }()
        let value = targetHost.withCString { host in
            profile.user.withCString { user in
                profile.domain.withCString { domain in
                    password.withCString { password in
                        (profile.caPEM ?? "").withCString { ca in
                            func open(_ fingerprint: UnsafePointer<CChar>?) -> OpaquePointer? {
                                var options = FS_RDPOptions(host: host, port: targetPort, user: user,
                                                            domain: domain, password: password, ca_pem: ca,
                                                            trust_mode: UInt8(profile.trustMode.rawValue), fingerprint: fingerprint)
                                if let effectiveSNI {
                                    return effectiveSNI.withCString { sniPtr in
                                        fs_rdp_open_with_sni(&options, sniPtr)
                                    }
                                }
                                return fs_rdp_open_with_sni(&options, nil)
                            }
                            if let fingerprint = profile.fingerprint { return fingerprint.withCString { open($0) } }
                            return open(nil)
                        }
                    }
                }
            }
        }
        guard let value else { return nil }
        pointer = value
    }

    func phase() -> Int32 { fs_rdp_phase(pointer) }

    func matches(_ other: RDPHandle) -> Bool { pointer == other.pointer }

    func send(_ input: RDPInput) {
        func packet(_ kind: Int32, _ flag: Bool = false, _ code: UInt16 = 0,
                    _ x: UInt16 = 0, _ y: UInt16 = 0, _ delta: Int16 = 0) {
            fs_rdp_input(pointer, FS_RDPInput(kind: UInt8(kind), flags: flag ? 1 : 0, code: code,
                                                    x: x, y: y, delta: delta))
        }
        switch input {
        case let .mouseMove(x, y): packet(FS_RDP_MOVE, false, 0, x, y)
        case let .mouseButton(x, y, button, down): packet(FS_RDP_BUTTON, down, UInt16(button), x, y)
        case let .wheel(x, y, delta, horizontal): packet(FS_RDP_WHEEL, horizontal, 0, x, y, delta)
        case let .scanCode(code, down): packet(FS_RDP_SCAN, down, code)
        case let .unicode(code, down): packet(FS_RDP_UNICODE, down, code)
        case .releaseAll: packet(FS_RDP_RELEASE_ALL)
        }
    }

    func shortcut(_ code: UInt16) {
        fs_rdp_input(pointer, FS_RDPInput(kind: UInt8(FS_RDP_SHORTCUT), flags: 0, code: code, x: 0, y: 0, delta: 0))
    }

    @discardableResult
    func requestResolution(width: UInt16, height: UInt16, scale: UInt16 = 100) -> Bool {
        fs_rdp_request_resolution(pointer, width, height, scale) == 1
    }

    func pendingFingerprint() -> String? {
        var buffer = [CChar](repeating: 0, count: Int(FS_RDP_FINGERPRINT_LENGTH) + 1)
        return buffer.withUnsafeMutableBufferPointer { bytes in
            guard let address = bytes.baseAddress,
                  fs_rdp_pending_fingerprint(pointer, address, bytes.count) == 1 else { return nil }
            return String(cString: address)
        }
    }

    func confirmFingerprint(_ fingerprint: String) -> Bool {
        fingerprint.withCString { fs_rdp_confirm_fingerprint(pointer, $0) == 1 }
    }

    func stats() -> FS_RDPStats? {
        var result = FS_RDPStats()
        return fs_rdp_stats(pointer, &result) == 1 ? result : nil
    }

    func frame() -> CGImage? {
        var info = FS_RDPFrameInfo()
        guard let lease = fs_rdp_take_frame(pointer, &info) else { return nil }
        let width = Int(info.width), height = Int(info.height)
        guard let bytes = info.bytes, (1...4_096).contains(width), (1...4_096).contains(height),
              info.length == width * height * 4,
              let provider = CGDataProvider(dataInfo: UnsafeMutableRawPointer(lease), data: bytes,
                                            size: info.length, releaseData: { lease, _, _ in
                  if let lease { fs_rdp_frame_release(OpaquePointer(lease)) }
              }) else {
            fs_rdp_frame_release(lease)
            return nil
        }
        // RDP bitmap alpha is not display transparency. Paint opaque RGB regardless of padding.
        let bitmap = CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue))
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: bitmap, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

@MainActor
final class RDPWorkers {
    static let shared = RDPWorkers()
    private var idleWaiters: [@MainActor @Sendable () -> Void] = []
    private var pending = 0
    var hasPending: Bool { pending > 0 }

    func retire(_ handle: RDPHandle, finished: @escaping @MainActor @Sendable () -> Void) {
        fs_rdp_cancel(handle.pointer)
        pending += 1
        DispatchQueue.global(qos: .userInitiated).async {
            fs_rdp_destroy(handle.pointer)
            Task { @MainActor in
                self.pending -= 1
                finished()
                if !self.hasPending {
                    let waiters = self.idleWaiters
                    self.idleWaiters.removeAll()
                    for waiter in waiters { waiter() }
                }
            }
        }
    }

    func whenIdle(_ finish: @escaping @MainActor @Sendable () -> Void) {
        if hasPending { idleWaiters.append(finish) }
        else { Task { @MainActor in finish() } }
    }
}
