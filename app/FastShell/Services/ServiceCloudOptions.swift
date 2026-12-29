import Foundation

struct K8sTunnelTarget: Codable, Equatable, Sendable {
    var kubeProfileID: UUID
    var namespace: String = "default"
    var targetKind: String = "service" // "service" | "pod"
    var targetName: String = ""
    var remotePort: UInt16 = 80

    init(
        kubeProfileID: UUID,
        namespace: String = "default",
        targetKind: String = "service",
        targetName: String = "",
        remotePort: UInt16 = 80
    ) {
        self.kubeProfileID = kubeProfileID
        self.namespace = namespace
        self.targetKind = targetKind
        self.targetName = targetName
        self.remotePort = remotePort
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kubeProfileID = try c.decode(UUID.self, forKey: .kubeProfileID)
        namespace = try c.decodeIfPresent(String.self, forKey: .namespace) ?? "default"
        targetKind = try c.decodeIfPresent(String.self, forKey: .targetKind) ?? "service"
        targetName = try c.decodeIfPresent(String.self, forKey: .targetName) ?? ""
        remotePort = try c.decodeIfPresent(UInt16.self, forKey: .remotePort) ?? 80
    }
}

struct MongoConnectionOptions: Codable, Equatable, Sendable {
    var uri: String? = nil
    var database: String = "admin"
    var authSource: String = "admin"
    var authMechanism: String = "" // "" (auto) | "SCRAM-SHA-256" | "SCRAM-SHA-1"
    var directConnection: Bool = true
    var insecureSkipVerify: Bool = false

    init(
        uri: String? = nil,
        database: String = "admin",
        authSource: String = "admin",
        authMechanism: String = "",
        directConnection: Bool = true,
        insecureSkipVerify: Bool = false
    ) {
        self.uri = uri
        self.database = database
        self.authSource = authSource
        self.authMechanism = authMechanism
        self.directConnection = directConnection
        self.insecureSkipVerify = insecureSkipVerify
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uri = try c.decodeIfPresent(String.self, forKey: .uri)
        database = try c.decodeIfPresent(String.self, forKey: .database) ?? "admin"
        authSource = try c.decodeIfPresent(String.self, forKey: .authSource) ?? "admin"
        authMechanism = try c.decodeIfPresent(String.self, forKey: .authMechanism) ?? ""
        directConnection = try c.decodeIfPresent(Bool.self, forKey: .directConnection) ?? true
        insecureSkipVerify = try c.decodeIfPresent(Bool.self, forKey: .insecureSkipVerify) ?? false
    }
}

struct KubernetesOptions: Codable, Equatable, Sendable {
    var kubeconfigPath: String? = nil
    var kubeconfigYAML: String? = nil
    var contextName: String? = nil
    var defaultNamespace: String = "default"
    var useBearerToken: Bool = false
    var insecureSkipTLSVerify: Bool = false

    init(
        kubeconfigPath: String? = nil,
        kubeconfigYAML: String? = nil,
        contextName: String? = nil,
        defaultNamespace: String = "default",
        useBearerToken: Bool = false,
        insecureSkipTLSVerify: Bool = false
    ) {
        self.kubeconfigPath = kubeconfigPath
        self.kubeconfigYAML = kubeconfigYAML
        self.contextName = contextName
        self.defaultNamespace = defaultNamespace
        self.useBearerToken = useBearerToken
        self.insecureSkipTLSVerify = insecureSkipTLSVerify
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kubeconfigPath = try c.decodeIfPresent(String.self, forKey: .kubeconfigPath)
        kubeconfigYAML = try c.decodeIfPresent(String.self, forKey: .kubeconfigYAML)
        contextName = try c.decodeIfPresent(String.self, forKey: .contextName)
        defaultNamespace = try c.decodeIfPresent(String.self, forKey: .defaultNamespace) ?? "default"
        useBearerToken = try c.decodeIfPresent(Bool.self, forKey: .useBearerToken) ?? false
        insecureSkipTLSVerify = try c.decodeIfPresent(Bool.self, forKey: .insecureSkipTLSVerify) ?? false
    }
}

enum ObjectStorageProviderKind: String, CaseIterable, Codable, Sendable {
    case awsS3 = "s3"
    case aliyunOSS = "aliyun_oss"
    case tencentCOS = "tencent_cos"
    case minio = "minio"
    case cloudflareR2 = "cloudflare_r2"
    case custom = "custom"

    var brandIconKey: String? {
        switch self {
        case .awsS3: "aws"
        case .aliyunOSS: "aliyun"
        case .tencentCOS: "tencent"
        case .minio: "minio"
        case .cloudflareR2: "cloudflare"
        case .custom: nil
        }
    }

    var titleResource: LocalizedStringResource {
        switch self {
        case .awsS3: "Amazon S3"
        case .aliyunOSS: "阿里云 OSS"
        case .tencentCOS: "腾讯云 COS"
        case .minio: "MinIO / 私有对象存储"
        case .cloudflareR2: "Cloudflare R2"
        case .custom: "自定义 S3 兼容服务"
        }
    }

    var defaultRegion: String {
        switch self {
        case .awsS3: "us-east-1"
        case .aliyunOSS: "cn-hangzhou"
        case .tencentCOS: "ap-guangzhou"
        case .minio: "us-east-1"
        case .cloudflareR2: "auto"
        case .custom: "us-east-1"
        }
    }

    var defaultForcePathStyle: Bool {
        switch self {
        case .minio, .custom: true
        case .awsS3, .aliyunOSS, .tencentCOS, .cloudflareR2: false
        }
    }

    func suggestedEndpoint(region: String) -> String {
        let r = region.trimmingCharacters(in: .whitespacesAndNewlines)
        let eff = r.isEmpty ? defaultRegion : r
        switch self {
        case .awsS3: return "https://s3.\(eff).amazonaws.com"
        case .aliyunOSS: return "https://oss-\(eff).aliyuncs.com"
        case .tencentCOS: return "https://cos.\(eff).myqcloud.com"
        case .minio: return "http://127.0.0.1:9000"
        case .cloudflareR2: return "https://<account_id>.r2.cloudflarestorage.com"
        case .custom: return "https://s3.example.com"
        }
    }
}

struct ObjectStorageOptions: Codable, Equatable, Sendable {
    var provider: ObjectStorageProviderKind = .awsS3
    var endpointURL: String = "https://s3.us-east-1.amazonaws.com"
    var region: String = "us-east-1"
    var defaultBucket: String = ""
    var forcePathStyle: Bool = false
    var insecureSkipTLSVerify: Bool = false

    init(
        provider: ObjectStorageProviderKind = .awsS3,
        endpointURL: String = "https://s3.us-east-1.amazonaws.com",
        region: String = "us-east-1",
        defaultBucket: String = "",
        forcePathStyle: Bool = false,
        insecureSkipTLSVerify: Bool = false
    ) {
        self.provider = provider
        self.endpointURL = endpointURL
        self.region = region
        self.defaultBucket = defaultBucket
        self.forcePathStyle = forcePathStyle
        self.insecureSkipTLSVerify = insecureSkipTLSVerify
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let p = try c.decodeIfPresent(ObjectStorageProviderKind.self, forKey: .provider) ?? .awsS3
        provider = p
        let reg = try c.decodeIfPresent(String.self, forKey: .region) ?? p.defaultRegion
        region = reg
        endpointURL = try c.decodeIfPresent(String.self, forKey: .endpointURL) ?? p.suggestedEndpoint(region: reg)
        defaultBucket = try c.decodeIfPresent(String.self, forKey: .defaultBucket) ?? ""
        forcePathStyle = try c.decodeIfPresent(Bool.self, forKey: .forcePathStyle) ?? p.defaultForcePathStyle
        insecureSkipTLSVerify = try c.decodeIfPresent(Bool.self, forKey: .insecureSkipTLSVerify) ?? false
    }
}

struct KafkaLocalSchemaConfig: Codable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Codable, Sendable {
        case none = ""
        case protobuf = "protobuf"
        case avro = "avro"

        var titleResource: LocalizedStringResource {
            switch self {
            case .none: "不附带本地 Schema"
            case .protobuf: "Protobuf (.proto)"
            case .avro: "Avro (.avsc)"
            }
        }
    }

    var kind: Kind = .none
    var schemaText: String = ""
    var protobufMessageType: String = ""

    var isActive: Bool {
        kind != .none && !schemaText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
