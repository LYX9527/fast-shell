/// Ordinary selection never accumulates; entering or exiting batch mode starts empty.
struct SFTPSelection {
    private var single: [UInt8]?
    private var checked: Set<[UInt8]>?

    var isBatch: Bool { checked != nil }
    func contains(_ id: [UInt8]) -> Bool { checked?.contains(id) ?? (single == id) }

    mutating func select(_ id: [UInt8]) {
        if isBatch {
            if checked?.remove(id) == nil { checked?.insert(id) }
        } else { single = id }
    }

    mutating func startBatch() { single = nil; checked = [] }
    mutating func clearItems() { if isBatch { startBatch() } else { single = nil } }
    mutating func clear() { self = Self() }
}
