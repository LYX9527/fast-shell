import Foundation

/// Choose one non-loopback interface from adjacent snapshots. Never add rates
/// across interfaces (a bridge and its uplink may count the same packets).
struct NetworkActivity {
    typealias Counters = (rx: UInt64, tx: UInt64)
    typealias Rate = (rx: Double, tx: Double)

    private var previous: (uptime: Double, interfaces: [String: Counters])?
    private var selected: String?

    mutating func reset() {
        previous = nil
        selected = nil
    }

    mutating func sample(_ interfaces: [String: Counters], uptime: Double?, preferred: String?)
        -> (interface: String?, rate: Rate?, compared: Bool) {
        let preferred = preferred.flatMap { interfaces[$0] == nil ? nil : $0 }
        let old = previous
        previous = uptime.map { ($0, interfaces) }
        let elapsed = uptime.flatMap { now in old.map { now - $0.uptime } }
        guard let old, let elapsed, elapsed > 0, elapsed.isFinite else {
            selected = preferred ?? (interfaces.count == 1 ? interfaces.keys.first : nil)
            return (selected, nil, false)
        }

        var rates: [String: Rate] = [:]
        for (name, current) in interfaces {
            guard let before = old.interfaces[name], current.rx >= before.rx, current.tx >= before.tx else { continue }
            let rx = Double(current.rx - before.rx) / elapsed
            let tx = Double(current.tx - before.tx) / elapsed
            if (rx + tx).isFinite { rates[name] = (rx, tx) }
        }
        func activity(_ name: String) -> Double { rates[name].map { $0.rx + $0.tx } ?? 0 }
        let busiest = rates.keys.filter { activity($0) > 0 }.min { left, right in
            if activity(left) != activity(right) { return activity(left) > activity(right) }
            if left == preferred || right == preferred { return left == preferred }
            if left == selected || right == selected { return left == selected }
            return left < right
        }
        if let busiest {
            // Stick to an active incumbent on small fluctuations and ties.
            let incumbent = selected.map(activity) ?? 0
            if incumbent == 0 || activity(busiest) / incumbent > 2 { selected = busiest }
        } else {
            selected = preferred ?? selected.flatMap { interfaces[$0] == nil ? nil : $0 }
                ?? (interfaces.count == 1 ? interfaces.keys.first : nil)
        }
        return (selected, selected.flatMap { rates[$0] }, true)
    }
}
