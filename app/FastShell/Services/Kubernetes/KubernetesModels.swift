import Foundation

enum KubeResourceTab: String, CaseIterable, Sendable {
    case pods
    case deployments
    case services
    case events
    case configMaps
    case secrets
    case portForwards

    var titleResource: LocalizedStringResource {
        switch self {
        case .pods: "Pods"
        case .deployments: "Deployments"
        case .services: "Services"
        case .events: "Events"
        case .configMaps: "ConfigMaps"
        case .secrets: "Secrets"
        case .portForwards: "端口转发"
        }
    }

    var symbol: String {
        switch self {
        case .pods: "cube.fill"
        case .deployments: "square.stack.3d.up.fill"
        case .services: "network"
        case .events: "exclamationmark.bubble.fill"
        case .configMaps: "doc.text"
        case .secrets: "key.fill"
        case .portForwards: "arrow.left.arrow.right.circle.fill"
        }
    }
}

struct KubeEventItem: Identifiable, Equatable, Sendable {
    var id: String { "\(namespace)/\(name)" }
    let name: String
    let namespace: String
    let type: String // "Normal" | "Warning"
    let reason: String
    let involvedKind: String
    let involvedName: String
    let message: String
    let count: Int
    let sourceComponent: String
    let firstTimestamp: Date?
    let lastTimestamp: Date?

    var isWarning: Bool {
        type.caseInsensitiveCompare("Normal") != .orderedSame
    }

    var involvedSummary: String {
        if involvedKind.isEmpty { return involvedName }
        if involvedName.isEmpty { return involvedKind }
        return "\(involvedKind)/\(involvedName)"
    }

    var effectiveDate: Date? {
        lastTimestamp ?? firstTimestamp
    }
}

struct KubePodItem: Identifiable, Equatable, Sendable {
    var id: String { "\(namespace)/\(name)" }
    let name: String
    let namespace: String
    let phase: String
    let readyContainers: Int
    let totalContainers: Int
    let restarts: Int
    let podIP: String
    let nodeName: String
    let createdAt: Date?
    let containers: [String]
    let labels: [String: String]

    var readySummary: String { "\(readyContainers)/\(totalContainers)" }
    var isHealthy: Bool {
        (phase == "Running" && readyContainers == totalContainers && totalContainers > 0) || phase == "Succeeded"
    }
}

struct KubeDeploymentItem: Identifiable, Equatable, Sendable {
    var id: String { "\(namespace)/\(name)" }
    let name: String
    let namespace: String
    let desiredReplicas: Int
    let readyReplicas: Int
    let updatedReplicas: Int
    let availableReplicas: Int
    let images: [String]
    let createdAt: Date?
    let restartedAtAnnotation: String?

    var replicaSummary: String { "\(readyReplicas)/\(desiredReplicas)" }
}

struct KubeServicePort: Identifiable, Equatable, Sendable {
    var id: String { "\(name):\(port):\(proto)" }
    let name: String
    let port: UInt16
    let targetPortString: String
    let nodePort: UInt16?
    let proto: String
}

struct KubeServiceItem: Identifiable, Equatable, Sendable {
    var id: String { "\(namespace)/\(name)" }
    let name: String
    let namespace: String
    let serviceType: String
    let clusterIP: String
    let externalIPs: [String]
    let ports: [KubeServicePort]
    let selector: [String: String]
    let createdAt: Date?

    var portsSummary: String {
        ports.map { p in
            let np = p.nodePort.map { ":\($0)" } ?? ""
            return "\(p.port)→\(p.targetPortString)\(np)/\(p.proto)"
        }.joined(separator: ", ")
    }
}

struct KubeKeyValueResource: Identifiable, Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case configMap = "ConfigMap"
        case secret = "Secret"
    }

    var id: String { "\(kind.rawValue):\(namespace)/\(name)" }
    let kind: Kind
    let name: String
    let namespace: String
    let secretType: String?
    /// Decoded UTF-8 values (for `Secret`, base64-decoded UTF-8 or `base64:<raw>` when binary).
    let entries: [String: String]
    let rawResourceJSON: String
    let createdAt: Date?
}

struct KubeActivePortForward: Identifiable, Equatable, Sendable {
    let id: UUID
    let clusterContext: String
    let namespace: String
    let targetKind: String // "service" | "pod"
    let targetName: String
    let resolvedPodName: String
    let remotePort: UInt16
    let localPort: UInt16
    let startedAt: Date

    var localEndpoint: String { "127.0.0.1:\(localPort)" }
    var targetSummary: String { "\(namespace)/\(targetKind)/\(targetName):\(remotePort)" }
}

enum KubeAgeFormatter {
    nonisolated(unsafe) private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseTimestamp(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return isoFrac.date(from: raw) ?? isoPlain.date(from: raw)
    }

    static func shortAge(since date: Date?) -> String {
        guard let date else { return "—" }
        let sec = max(0, Int(Date().timeIntervalSince(date)))
        if sec < 60 { return "\(sec)s" }
        if sec < 3600 { return "\(sec / 60)m" }
        if sec < 86_400 { return "\(sec / 3600)h" }
        return "\(sec / 86_400)d"
    }
}
