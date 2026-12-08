import CommonCrypto
import CryptoKit
import Foundation
import Security

/// RFC 5802 / RFC 7677 SCRAM-SHA-256 client authentication state machine.
struct PGSCRAMState: Sendable {
    let password: String
    let clientNonce: String
    let clientFirstBare: String
    var clientFirstMessage: String { "n,,\(clientFirstBare)" }
    private var expectedServerSignature: Data?

    init(password: String, nonce: String? = nil) {
        self.password = password
        if let nonce {
            self.clientNonce = nonce
        } else {
            var random = [UInt8](repeating: 0, count: 18)
            _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
            self.clientNonce = Data(random).base64EncodedString()
        }
        self.clientFirstBare = "n=,r=\(clientNonce)"
    }

    mutating func processServerFirst(_ serverFirst: String) throws -> String {
        var attrs: [String: String] = [:]
        for part in serverFirst.split(separator: ",") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<eq])
            let val = String(part[part.index(after: eq)...])
            attrs[key] = val
        }
        guard let serverNonce = attrs["r"], serverNonce.hasPrefix(clientNonce),
              let saltB64 = attrs["s"], let salt = Data(base64Encoded: saltB64),
              let iterStr = attrs["i"], let iterations = Int(iterStr),
              (1...1_000_000).contains(iterations) else {
            throw VectorDBError(WorkbenchLocalization.string("PostgreSQL SCRAM-SHA-256 握手参数无效。"))
        }

        let saltedPassword = try Self.pbkdf2SHA256(password: password, salt: salt, iterations: iterations)
        let saltedKey = SymmetricKey(data: saltedPassword)
        let clientKey = Data(HMAC<SHA256>.authenticationCode(for: Data("Client Key".utf8), using: saltedKey))
        let storedKey = Data(SHA256.hash(data: clientKey))
        let serverKey = Data(HMAC<SHA256>.authenticationCode(for: Data("Server Key".utf8), using: saltedKey))

        let clientFinalWithoutProof = "c=biws,r=\(serverNonce)"
        let authMessage = "\(clientFirstBare),\(serverFirst),\(clientFinalWithoutProof)"
        let authBytes = Data(authMessage.utf8)

        let clientSignature = Data(HMAC<SHA256>.authenticationCode(for: authBytes, using: SymmetricKey(data: storedKey)))
        let proof = Data(zip(clientKey, clientSignature).map(^))
        expectedServerSignature = Data(HMAC<SHA256>.authenticationCode(for: authBytes, using: SymmetricKey(data: serverKey)))

        return "\(clientFinalWithoutProof),p=\(proof.base64EncodedString())"
    }

    func verifyServerFinal(_ serverFinal: String) throws {
        guard let expected = expectedServerSignature else {
            throw VectorDBError(WorkbenchLocalization.string("SCRAM-SHA-256 服务端签名校验状态异常。"))
        }
        let expectedTag = "v=\(expected.base64EncodedString())"
        let parts = serverFinal.split(separator: ",").map(String.init)
        guard parts.contains(expectedTag) else {
            throw VectorDBError(WorkbenchLocalization.string("PostgreSQL SCRAM-SHA-256 服务端签名不匹配。"))
        }
    }

    private static func pbkdf2SHA256(password: String, salt: Data, iterations: Int) throws -> Data {
        let passBytes = Array(password.utf8)
        let saltBytes = Array(salt)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            passBytes.map { CChar(bitPattern: $0) }, passBytes.count,
            saltBytes, saltBytes.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            UInt32(iterations),
            &derived, derived.count
        )
        guard status == kCCSuccess else {
            throw VectorDBError(WorkbenchLocalization.string("SCRAM-SHA-256 密钥派生失败。"))
        }
        return Data(derived)
    }
}
