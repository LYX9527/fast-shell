struct SSHTransferProgress: Equatable, Sendable {
    let copied: UInt64
    let total: UInt64?

    init(copied: UInt64, total: UInt64? = nil) {
        self.copied = copied
        self.total = total
    }

    init?(payload: [UInt8], totalKnown: Bool) {
        guard payload.count == 16 else { return nil }
        func decode(_ range: Range<Int>) -> UInt64 {
            payload[range].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        copied = decode(0..<8)
        let size = decode(8..<16)
        guard totalKnown ? copied <= size : size == 0 else { return nil }
        total = totalKnown ? size : nil
    }
}
