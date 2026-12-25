import CoreFoundation
import Foundation
import SwiftUI
import WorkbenchConnectors

/// Subsequence fuzzy + Chinese Pinyin initials scorer and hit-highlighting engine for `⌘K` Command Palette 2.0.
enum WorkbenchFuzzyScorer {
    struct MatchResult {
        let score: Int
        let titleHitIndices: Set<Int>
    }

    private final class PinyinCache: @unchecked Sendable {
        static let shared = PinyinCache()
        private let lock = NSLock()
        private var initialsByChar: [Character: Character] = [:]

        func initial(for ch: Character) -> Character? {
            if ch.isASCII {
                return ch.lowercased().first
            }
            lock.lock()
            if let cached = initialsByChar[ch] {
                lock.unlock()
                return cached
            }
            lock.unlock()

            guard let scalar = ch.unicodeScalars.first,
                  (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value) else {
                return nil
            }
            let mutable = CFStringCreateMutableCopy(kCFAllocatorDefault, 0, String(ch) as CFString)
            guard let mutable else { return nil }
            CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false)
            CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
            let latin = (mutable as String).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let first = latin.first, first.isASCII && first.isLetter else { return nil }

            lock.lock()
            if initialsByChar.count > 4096 { initialsByChar.removeAll(keepingCapacity: true) }
            initialsByChar[ch] = first
            lock.unlock()
            return first
        }
    }

    static func score(query rawQuery: String, title: String, fields: [String]) -> MatchResult? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return MatchResult(score: 0, titleHitIndices: []) }
        let tokens = trimmed.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return MatchResult(score: 0, titleHitIndices: []) }

        var totalScore = 0
        var titleHits: Set<Int> = []

        for token in tokens {
            if let titleMatch = scoreToken(token, in: title) {
                totalScore += titleMatch.score + 40
                titleHits.formUnion(titleMatch.indices)
                continue
            }
            var bestFieldScore: Int?
            for field in fields where !field.isEmpty {
                if let m = scoreToken(token, in: field) {
                    if bestFieldScore == nil || m.score > bestFieldScore! {
                        bestFieldScore = m.score
                    }
                }
            }
            guard let fieldScore = bestFieldScore else { return nil }
            totalScore += fieldScore
        }
        return MatchResult(score: totalScore, titleHitIndices: titleHits)
    }

    private static func scoreToken(_ token: String, in candidate: String) -> (score: Int, indices: Set<Int>)? {
        guard !candidate.isEmpty else { return nil }
        let candChars = Array(candidate)
        let candLower = candChars.map { String($0).lowercased() }
        let tokChars = Array(token)

        // 1. Exact substring boost
        if let range = candidate.range(of: token, options: [.caseInsensitive, .diacriticInsensitive]) {
            let startIdx = candidate.distance(from: candidate.startIndex, to: range.lowerBound)
            let len = candidate.distance(from: range.lowerBound, to: range.upperBound)
            let hits = Set(startIdx..<(startIdx + max(1, len)))
            let prefixBonus = startIdx == 0 ? 80 : 35
            return (140 + prefixBonus - min(startIdx, 30), hits)
        }

        // 2. Subsequence + Chinese Pinyin initial matching
        var tokIdx = 0
        var hits: Set<Int> = []
        var streak = 0
        var score = 40

        for (i, ch) in candChars.enumerated() where tokIdx < tokChars.count {
            let target = String(tokChars[tokIdx])
            let directMatch = candLower[i] == target
            let pinyinMatch = !directMatch && target.count == 1 && PinyinCache.shared.initial(for: ch) == tokChars[tokIdx]
            if directMatch || pinyinMatch {
                hits.insert(i)
                streak += 1
                score += (directMatch ? 14 : 11) + min(streak * 5, 25)
                if i == 0 || (i > 0 && !candChars[i - 1].isLetter && !candChars[i - 1].isNumber) {
                    score += 12
                }
                tokIdx += 1
            } else {
                streak = 0
            }
        }

        guard tokIdx == tokChars.count else { return nil }
        return (score, hits)
    }

    static func highlightedText(_ text: String, hitIndices: Set<Int>, baseColor: Color, hitColor: Color) -> AttributedString {
        guard !hitIndices.isEmpty else {
            var plain = AttributedString(text)
            plain.foregroundColor = baseColor
            return plain
        }
        var result = AttributedString()
        for (idx, ch) in text.enumerated() {
            var part = AttributedString(String(ch))
            if hitIndices.contains(idx) {
                part.foregroundColor = hitColor
                part.inlinePresentationIntent = .stronglyEmphasized
            } else {
                part.foregroundColor = baseColor
            }
            result.append(part)
        }
        return result
    }
}

/// Instant Direct-Connect URI & `>` Slash Command Parser for `⌘K` Command Palette 2.0.
enum DirectConnectCommandParser {
    enum Action {
        case ssh(user: String, host: String, port: UInt16)
        case database(engine: JDBCEngine, user: String, password: String, host: String, port: UInt16, database: String)
        case service(kind: ServiceKind, host: String, port: UInt16, password: String, tls: Bool)
        case rdp(user: String, host: String, port: UInt16)
        case vnc(host: String, port: UInt16)
        case setEnvironment(EnvironmentTier?)
        case applySplit(WorkbenchSplitPreset)
        case openNetworkDiagnostics
        case openIncidentTimeline
    }

    struct ParsedCommand {
        let title: String
        let subtitle: String
        let badge: String
        let icon: String
        let action: Action
    }

    static func parse(_ rawQuery: String, locale: Locale = .current) -> ParsedCommand? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. `>` Command mode (`> env prod`, `> split`, `> diag`, `> report`)
        if trimmed.hasPrefix(">") {
            let body = trimmed.dropFirst().trimmingCharacters(in: .whitespaces).lowercased()
            if body.hasPrefix("env") {
                let arg = body.dropFirst(3).trimmingCharacters(in: .whitespaces)
                let tier: EnvironmentTier? = switch arg {
                case "prod", "production": .prod
                case "staging", "stage", "pre": .staging
                case "dev": .dev
                case "local": .local
                case "all", "clear", "none", "": nil
                default: .prod
                }
                let label = tier?.rawValue ?? WorkbenchLocalization.string("全部环境", locale: locale)
                return ParsedCommand(
                    title: WorkbenchLocalization.string("切换全局环境上下文 → \(label)", locale: locale),
                    subtitle: "> env \(arg.isEmpty ? "all" : arg)",
                    badge: "ENV",
                    icon: "globe.americas.fill",
                    action: .setEnvironment(tier)
                )
            }
            if body.hasPrefix("split") {
                let arg = body.dropFirst(5).trimmingCharacters(in: .whitespaces)
                let preset: WorkbenchSplitPreset = switch arg {
                case "1x1", "single", "off": .single
                case "1x2", "v", "vertical": .stacked
                case "2x2", "grid": .grid2x2
                case "1x2r", "pin", "3", "品": .leftOneRightTwo
                case "2x1l": .leftTwoRightOne
                default: .sideBySide
                }
                return ParsedCommand(
                    title: WorkbenchLocalization.string("切换分屏布局 → \(WorkbenchLocalization.string(preset.titleResource, locale: locale))", locale: locale),
                    subtitle: "> split \(preset.rawValue)",
                    badge: "Layout",
                    icon: preset.symbol,
                    action: .applySplit(preset)
                )
            }
            if body == "diag" || body.hasPrefix("net") || body.hasPrefix("tls") {
                return ParsedCommand(
                    title: WorkbenchLocalization.string("打开双视角网络与 X.509 证书链诊断工作台", locale: locale),
                    subtitle: "Local Mac / SSH Bastion · TCP / MTR / Dig / X.509 CA",
                    badge: "NetDiag",
                    icon: "network",
                    action: .openNetworkDiagnostics
                )
            }
            if body == "report" || body.hasPrefix("timeline") || body.hasPrefix("postmortem") {
                return ParsedCommand(
                    title: WorkbenchLocalization.string("打开事故时间线与零信任脱敏复盘导出器", locale: locale),
                    subtitle: "Markdown / Standalone HTML Redacted Postmortem",
                    badge: "Postmortem",
                    icon: "timeline.selection",
                    action: .openIncidentTimeline
                )
            }
        }

        // 2. `ssh user@host[:port]` shorthand
        if trimmed.lowercased().hasPrefix("ssh ") {
            var rest = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            var explicitPort: UInt16?
            let tokens = rest.split(whereSeparator: \.isWhitespace).map(String.init)
            if let pIdx = tokens.firstIndex(of: "-p"), pIdx + 1 < tokens.count, let p = UInt16(tokens[pIdx + 1]) {
                explicitPort = p
                rest = tokens.enumerated().filter { $0.offset != pIdx && $0.offset != pIdx + 1 }.map(\.element).first ?? ""
            } else if let first = tokens.first {
                rest = first
            }
            if let parsed = parseUserHostPort(rest, defaultUser: NSUserName(), defaultPort: explicitPort ?? 22) {
                return ParsedCommand(
                    title: WorkbenchLocalization.string("即时直连 SSH：\(parsed.user)@\(parsed.host):\(parsed.port)", locale: locale),
                    subtitle: "Instant Direct SSH Connect",
                    badge: "SSH 直连",
                    icon: "terminal.fill",
                    action: .ssh(user: parsed.user, host: parsed.host, port: parsed.port)
                )
            }
        }

        // 3. Standard URI schemes (`ssh://`, `mysql://`, `postgres://`, `redis://`, `rdp://`, `vnc://`, etc.)
        guard trimmed.contains("://"), let comp = URLComponents(string: trimmed),
              let scheme = comp.scheme?.lowercased() else { return nil }

        if scheme == "sqlite", !comp.path.isEmpty {
            return ParsedCommand(
                title: WorkbenchLocalization.string("即时打开 SQLite：\(comp.path)", locale: locale),
                subtitle: trimmed,
                badge: "SQLite",
                icon: "cylinder.fill",
                action: .database(engine: .sqlite, user: "", password: "", host: "", port: 0, database: comp.path)
            )
        }

        guard let host = comp.host, !host.isEmpty else { return nil }
        let user = comp.user ?? ""
        let pass = comp.password ?? ""
        let dbPath = comp.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        switch scheme {
        case "ssh":
            let port = UInt16(comp.port ?? 22)
            let sshUser = user.isEmpty ? NSUserName() : user
            return ParsedCommand(
                title: WorkbenchLocalization.string("即时直连 SSH：\(sshUser)@\(host):\(port)", locale: locale),
                subtitle: trimmed,
                badge: "SSH 直连",
                icon: "terminal.fill",
                action: .ssh(user: sshUser, host: host, port: port)
            )
        case "mysql", "mariadb", "postgres", "postgresql", "mssql", "sqlserver", "clickhouse", "oracle", "dm", "kingbase":
            let engine: JDBCEngine = switch scheme {
            case "mysql": .mysql
            case "mariadb": .mariadb
            case "postgres", "postgresql": .postgres
            case "mssql", "sqlserver": .sqlServer
            case "clickhouse": .clickHouse
            case "oracle": .oracle
            case "dm": .dm
            case "kingbase": .kingbase
            default: .postgres
            }
            let port = UInt16(comp.port ?? Int(engine.port ?? 5432))
            return ParsedCommand(
                title: WorkbenchLocalization.string("即时连接 \(engine.title)：\(host):\(port)\(dbPath.isEmpty ? "" : "/\(dbPath)")", locale: locale),
                subtitle: trimmed,
                badge: "\(engine.title) 直连",
                icon: engine.symbol,
                action: .database(engine: engine, user: user, password: pass, host: host, port: port, database: dbPath)
            )
        case "redis", "rediss", "kafka", "mqtt", "mqtts":
            let kind: ServiceKind = (scheme == "kafka") ? .kafka : ((scheme.hasPrefix("mqtt")) ? .mqtt : .redis)
            let tls = scheme == "rediss" || scheme == "mqtts"
            let defPort: UInt16 = kind == .redis ? (tls ? 6380 : 6379) : (kind == .kafka ? 9092 : (tls ? 8883 : 1883))
            let port = UInt16(comp.port ?? Int(defPort))
            return ParsedCommand(
                title: WorkbenchLocalization.string("即时连接 \(kind.title)：\(host):\(port)", locale: locale),
                subtitle: trimmed,
                badge: "\(kind.title) 直连",
                icon: kind.symbol,
                action: .service(kind: kind, host: host, port: port, password: pass, tls: tls)
            )
        case "rdp":
            let port = UInt16(comp.port ?? 3389)
            return ParsedCommand(
                title: WorkbenchLocalization.string("即时连接 RDP：\(host):\(port)", locale: locale),
                subtitle: trimmed,
                badge: "RDP 直连",
                icon: "display",
                action: .rdp(user: user, host: host, port: port)
            )
        case "vnc":
            let port = UInt16(comp.port ?? 5900)
            return ParsedCommand(
                title: WorkbenchLocalization.string("即时连接 VNC：\(host):\(port)", locale: locale),
                subtitle: trimmed,
                badge: "VNC 直连",
                icon: "display",
                action: .vnc(host: host, port: port)
            )
        default:
            return nil
        }
    }

    private static func parseUserHostPort(_ raw: String, defaultUser: String, defaultPort: UInt16) -> (user: String, host: String, port: UInt16)? {
        var rest = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty else { return nil }
        var user = defaultUser
        if let at = rest.firstIndex(of: "@") {
            let candidateUser = String(rest[..<at])
            if !candidateUser.isEmpty { user = candidateUser }
            rest = String(rest[rest.index(after: at)...])
        }
        guard let parsed = SSHTunnelBroker.splitHostPort(rest, defaultPort: defaultPort),
              !parsed.host.isEmpty else { return nil }
        return (user, parsed.host, parsed.port)
    }
}
