import Foundation

enum ServerDeepOpsSection: String, CaseIterable, Sendable {
    case processes
    case systemd
    case crontab
    case firewall

    var title: LocalizedStringResource {
        switch self {
        case .processes: "全量进程 (512B)"
        case .systemd: "Systemd 服务与日志"
        case .crontab: "Crontab 定时任务"
        case .firewall: "防火墙 ↔ 端口暴露矩阵"
        }
    }

    var symbol: String {
        switch self {
        case .processes: "cpu"
        case .systemd: "gearshape.2"
        case .crontab: "calendar.badge.clock"
        case .firewall: "shield.lefthalf.filled"
        }
    }
}

struct RemoteSystemdUnit: Identifiable, Equatable, Sendable {
    var id: String { unit }
    let unit: String
    let load: String
    let active: String
    let sub: String
    let summary: String

    var isRunning: Bool { sub == "running" || active == "active" }
    var isFailed: Bool { active == "failed" || sub == "failed" }

    static func parse(_ bytes: [UInt8]) -> [RemoteSystemdUnit] {
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.hasPrefix("fastshell-systemd-v1\n") else { return [] }
        let body = text.dropFirst("fastshell-systemd-v1\n".count)
        var units: [RemoteSystemdUnit] = []
        for rawLine in body.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line == "UNSUPPORTED" { continue }
            let cols = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard cols.count >= 5 else { continue }
            let name = String(cols[0]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            units.append(RemoteSystemdUnit(
                unit: name,
                load: String(cols[1]),
                active: String(cols[2]),
                sub: String(cols[3]),
                summary: String(cols[4])
            ))
        }
        return units
    }

    static func parseJournal(_ bytes: [UInt8]) -> String {
        let text = String(decoding: bytes, as: UTF8.self)
        if text.hasPrefix("fastshell-journal-v1\n") {
            return String(text.dropFirst("fastshell-journal-v1\n".count))
        }
        return text
    }
}

struct RemoteCronEntry: Identifiable, Equatable, Sendable {
    var id = UUID()
    var enabled: Bool
    var schedule: String
    var command: String
    var isRawComment: Bool = false
    var rawText: String = ""

    var humanReadableSchedule: String {
        let trimmed = schedule.trimmingCharacters(in: .whitespaces)
        switch trimmed {
        case "* * * * *": return WorkbenchLocalization.string("每分钟执行")
        case "*/5 * * * *": return WorkbenchLocalization.string("每 5 分钟执行")
        case "*/15 * * * *": return WorkbenchLocalization.string("每 15 分钟执行")
        case "0 * * * *", "@hourly": return WorkbenchLocalization.string("每小时整点执行")
        case "0 0 * * *", "@daily", "@midnight": return WorkbenchLocalization.string("每天 00:00 执行")
        case "0 2 * * *": return WorkbenchLocalization.string("每天 02:00 执行")
        case "0 0 * * 0", "@weekly": return WorkbenchLocalization.string("每周日 00:00 执行")
        case "0 0 1 * *", "@monthly": return WorkbenchLocalization.string("每月 1 日 00:00 执行")
        case "@reboot": return WorkbenchLocalization.string("主机启动时执行")
        default:
            let parts = trimmed.split(separator: " ")
            if parts.count == 5, parts[0].allSatisfy(\.isNumber), parts[1].allSatisfy(\.isNumber),
               parts[2] == "*", parts[3] == "*", parts[4] == "*" {
                return WorkbenchLocalization.string("每天 \(String(format: "%02d:%02d", Int(parts[1]) ?? 0, Int(parts[0]) ?? 0)) 执行")
            }
            return trimmed
        }
    }

    static func parseAll(_ bytes: [UInt8]) -> (raw: String, systemRaw: String, entries: [RemoteCronEntry]) {
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasPrefix("fastshell-cron-v1\n") {
            text = String(text.dropFirst("fastshell-cron-v1\n".count))
        }
        let userSection: String
        let systemSection: String
        if let range = text.range(of: "\n# SYSTEM_CRONTAB\n") {
            let head = String(text[..<range.lowerBound])
            userSection = head.hasPrefix("# USER_CRONTAB\n")
                ? String(head.dropFirst("# USER_CRONTAB\n".count))
                : head
            systemSection = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if text.hasPrefix("# USER_CRONTAB\n") {
            userSection = String(text.dropFirst("# USER_CRONTAB\n".count))
            systemSection = ""
        } else {
            userSection = text
            systemSection = ""
        }

        var entries: [RemoteCronEntry] = []
        for rawLine in userSection.components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("#") {
                let uncommented = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if let parsed = splitCronLine(uncommented) {
                    entries.append(RemoteCronEntry(enabled: false, schedule: parsed.schedule, command: parsed.command))
                } else {
                    entries.append(RemoteCronEntry(enabled: true, schedule: "", command: "", isRawComment: true, rawText: rawLine))
                }
                continue
            }
            if let parsed = splitCronLine(trimmed) {
                entries.append(RemoteCronEntry(enabled: true, schedule: parsed.schedule, command: parsed.command))
            } else {
                entries.append(RemoteCronEntry(enabled: true, schedule: "", command: "", isRawComment: true, rawText: rawLine))
            }
        }
        return (userSection, systemSection, entries)
    }

    static func serialize(_ entries: [RemoteCronEntry]) -> String {
        let lines = entries.compactMap { entry -> String? in
            if entry.isRawComment {
                return entry.rawText
            }
            let sched = entry.schedule.trimmingCharacters(in: .whitespaces)
            let cmd = entry.command.trimmingCharacters(in: .whitespaces)
            guard !sched.isEmpty, !cmd.isEmpty else { return nil }
            return entry.enabled ? "\(sched) \(cmd)" : "# \(sched) \(cmd)"
        }
        return lines.isEmpty ? "\n" : (lines.joined(separator: "\n") + "\n")
    }

    private static let validCronNames: Set<String> = [
        "JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC",
        "SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT"
    ]

    private static func isValidCronField(_ token: Substring) -> Bool {
        guard !token.isEmpty else { return false }
        if token.allSatisfy({ $0.isNumber || "*/,-?".contains($0) }) {
            return token.contains(where: { $0.isNumber || $0 == "*" || $0 == "?" })
        }
        // Named months/weekdays (e.g. MON-FRI, JAN,JUN,DEC, MON/2)
        for part in token.split(whereSeparator: { ",-/".contains($0) }) {
            if part == "*" || part.allSatisfy(\.isNumber) { continue }
            if !validCronNames.contains(part.uppercased()) { return false }
        }
        return true
    }

    private static func splitCronLine(_ line: String) -> (schedule: String, command: String)? {
        if line.hasPrefix("@") {
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { return nil }
            let macro = parts[0].lowercased()
            guard ["@reboot", "@yearly", "@annually", "@monthly", "@weekly", "@daily", "@midnight", "@hourly"].contains(macro) else {
                return nil
            }
            return (String(parts[0]), String(parts[1]).trimmingCharacters(in: .whitespaces))
        }
        var tokens: [Substring] = []
        var idx = line.startIndex
        while tokens.count < 5, idx < line.endIndex {
            while idx < line.endIndex && line[idx].isWhitespace { idx = line.index(after: idx) }
            let start = idx
            while idx < line.endIndex && !line[idx].isWhitespace { idx = line.index(after: idx) }
            if start < idx { tokens.append(line[start..<idx]) }
        }
        guard tokens.count == 5, tokens.allSatisfy(isValidCronField) else { return nil }
        let rest = String(line[idx...]).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty, rest != "user-name command to be executed" else { return nil }
        return (tokens.joined(separator: " "), rest)
    }
}

struct FirewallExposureMatrix: Sendable {
    enum ExposureStatus: Sendable {
        case loopbackOnly
        case exposedNoFirewall
        case firewallAllowed
        case firewallRestricted

        var label: LocalizedStringResource {
            switch self {
            case .loopbackOnly: "仅本机回环 (安全)"
            case .exposedNoFirewall: "全网监听 · 无防火墙拦截"
            case .firewallAllowed: "防火墙显式放行"
            case .firewallRestricted: "公网监听 · 受防火墙策略约束"
            }
        }
    }

    struct Row: Identifiable, Sendable {
        var id: String { portItem.id }
        let portItem: RemoteListeningPortItem
        let status: ExposureStatus
    }

    let engine: String
    let rawRules: String
    let rows: [Row]

    static func parse(_ bytes: [UInt8]) -> FirewallExposureMatrix {
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasPrefix("fastshell-fw-v1\n") {
            text = String(text.dropFirst("fastshell-fw-v1\n".count))
        }
        var engine = "none"
        var rulesLines: [String] = []
        var portsLines: [String] = []
        enum Section { case none, engine, rules, ports }
        var sec: Section = .none
        for line in text.components(separatedBy: "\n") {
            if line == "# ENGINE" { sec = .engine; continue }
            if line == "# RULES" { sec = .rules; continue }
            if line == "# PORTS" { sec = .ports; continue }
            switch sec {
            case .none: break
            case .engine:
                let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { engine = t }
            case .rules:
                rulesLines.append(line)
            case .ports:
                if !line.isEmpty { portsLines.append(line) }
            }
        }
        let rawRules = rulesLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let ports = RemoteListeningPortItem.parse(Array(portsLines.joined(separator: "\n").utf8))
        let lowerEngine = engine.lowercased()
        let firewallInactive = lowerEngine == "none"
            || rawRules.localizedCaseInsensitiveContains("Status: inactive")
            || rawRules.isEmpty

        let rows = ports.sorted { $0.port == $1.port ? $0.proto < $1.proto : $0.port < $1.port }.map { item in
            let addr = item.localAddr.lowercased()
            let isLoopback = addr.hasPrefix("127.") || addr == "::1" || addr == "[::1]" || addr == "localhost"
            let status: ExposureStatus
            if isLoopback {
                status = .loopbackOnly
            } else if firewallInactive {
                status = .exposedNoFirewall
            } else if rulesMentionAllow(rawRules: rawRules, port: item.port) {
                status = .firewallAllowed
            } else {
                status = .firewallRestricted
            }
            return Row(portItem: item, status: status)
        }
        return FirewallExposureMatrix(engine: engine, rawRules: rawRules, rows: rows)
    }

    private static func rulesMentionAllow(rawRules: String, port: UInt16) -> Bool {
        let p = String(port)
        for line in rawRules.components(separatedBy: "\n") {
            let upper = line.uppercased()
            let mentionsPort = line.range(of: "(?:^|[^0-9])\(p)(?:[^0-9]|$)", options: .regularExpression) != nil
            if mentionsPort && (upper.contains("ALLOW") || upper.contains("ACCEPT") || upper.contains("PORTS:")) {
                return true
            }
        }
        return false
    }
}
