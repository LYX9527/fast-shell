import CryptoKit
import Darwin
import Foundation

struct SigningError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

struct Manifest: Codable, Equatable {
    let version: String
    let build: Int
    let asset: String
    let size: Int
    let sha256: String
}

let publicKeyVariable = "FASTSHELL_UPDATE_PUBLIC_KEY"
let signingKeyVariable = "FASTSHELL_UPDATE_SIGNING_KEY"
// Keep signed-update limits in sync with the app's verifier.
let maxVersionComponentDigits = 9
let maxBuild = 999_999_999
let installerSizeLimit = 256 * (1 << 20)
let environment = ProcessInfo.processInfo.environment
let fileManager = FileManager.default
let usage = """
    Usage: update-signing.swift generate-keypair <new-private-key-file>
           update-signing.swift validate-public-key
           update-signing.swift sign|verify <vMAJOR.MINOR.PATCH> <build> <path-to-canonical-dmg>
    """

func keyBytes(_ name: String) throws -> Data {
    guard let value = environment[name], value.utf8.count == 44,
          let bytes = Data(base64Encoded: value), bytes.count == 32,
          bytes.base64EncodedString() == value else {
        throw SigningError("\(name) must be canonical base64 for exactly 32 bytes.")
    }
    return bytes
}

func generateKeypair(at path: String) throws {
    let key = Curve25519.Signing.PrivateKey()
    // Write the seed to a new owner-only file, never to stdout or through a symlink.
    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
    guard fd >= 0 else { throw SigningError("Could not create a new private key file.") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
        try file.write(contentsOf: Data(key.rawRepresentation.base64EncodedString().utf8))
        try file.close()
    } catch {
        try? file.close()
        try? fileManager.removeItem(atPath: path)
        throw SigningError("Could not write the private key file.")
    }
    print(key.publicKey.rawRepresentation.base64EncodedString())
}

func isDecimal(_ text: Substring) -> Bool {
    !text.isEmpty && (text == "0" || text.first != "0") && text.utf8.allSatisfy { (48...57).contains($0) }
}

struct Release {
    let version: String
    let build: Int
    let dmg: URL
    var manifest: URL { dmg.deletingLastPathComponent().appendingPathComponent("FastShell-Update.json") }
    var signature: URL { dmg.deletingLastPathComponent().appendingPathComponent("FastShell-Update.sig") }

    init(tag: String, buildText: String, path: String) throws {
        let parts = tag.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
        guard tag.first == "v", parts.count == 3,
              parts.allSatisfy({ $0.utf8.count <= maxVersionComponentDigits && isDecimal($0) }) else {
            throw SigningError("Expected a stable vMAJOR.MINOR.PATCH tag with 1–9 digits per component and no leading zeroes.")
        }
        guard isDecimal(buildText[...]), let build = Int(buildText), (1...maxBuild).contains(build) else {
            throw SigningError("Expected a canonical build number from 1 to 999999999.")
        }
        self.version = String(tag.dropFirst())
        self.build = build
        self.dmg = URL(fileURLWithPath: path)
        guard dmg.lastPathComponent == "FastShell-\(version)-build\(build)-macos-arm64.dmg" else {
            throw SigningError("DMG filename must match the specified version and build for macOS arm64.")
        }
    }

    func measureDMG() throws -> Manifest {
        let file = try openRegularFile(dmg)
        defer { try? file.close() }
        var hash = SHA256()
        var size = 0
        while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
            guard size <= installerSizeLimit - data.count else {
                throw SigningError("DMG exceeds the 256 MiB verified download limit.")
            }
            size += data.count
            hash.update(data: data)
        }
        guard size > 0 else { throw SigningError("DMG must not be empty.") }
        let sha256 = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return Manifest(version: version, build: build, asset: dmg.lastPathComponent, size: size, sha256: sha256)
    }
}

func openRegularFile(_ url: URL) throws -> FileHandle {
    // Open without following a final symlink, and check the opened object rather than its path.
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw SigningError("Could not open the DMG, manifest, or signature.") }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
        close(fd)
        throw SigningError("The DMG, manifest, and signature must be regular files, not symlinks.")
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

func readSmallFile(_ url: URL, limit: Int) throws -> Data {
    let file = try openRegularFile(url)
    defer { try? file.close() }
    guard let data = try file.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
        throw SigningError("Unexpected manifest or signature size.")
    }
    return data
}

func sign(_ release: Release, publicKey: Curve25519.Signing.PublicKey) throws {
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: keyBytes(signingKeyVariable))
    guard publicKey.rawRepresentation == key.publicKey.rawRepresentation else {
        throw SigningError("The configured update public and signing keys do not match.")
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let manifest = try encoder.encode(release.measureDMG())
    let signature = try key.signature(for: manifest)
    try manifest.write(to: release.manifest, options: .withoutOverwriting)
    do {
        try signature.write(to: release.signature, options: .withoutOverwriting)
    } catch {
        try? fileManager.removeItem(at: release.manifest)
        throw error
    }
    print("Wrote FastShell-Update.json and FastShell-Update.sig.")
}

func verify(_ release: Release, publicKey: Curve25519.Signing.PublicKey) throws {
    let manifest = try readSmallFile(release.manifest, limit: 4096)
    let signature = try readSmallFile(release.signature, limit: 64)
    guard signature.count == 64, publicKey.isValidSignature(signature, for: manifest) else {
        throw SigningError("Invalid update manifest signature.")
    }
    guard let object = try JSONSerialization.jsonObject(with: manifest) as? [String: Any],
          Set(object.keys) == ["version", "build", "asset", "size", "sha256"],
          try JSONDecoder().decode(Manifest.self, from: manifest) == release.measureDMG() else {
        throw SigningError("The signed manifest does not match this release and DMG.")
    }
    print("Update manifest signature and DMG verified.")
}

func run(_ args: [String]) throws {
    switch (args.first, args.count) {
    case ("generate-keypair", 2):
        try generateKeypair(at: args[1])
    case ("validate-public-key", 1):
        _ = try Curve25519.Signing.PublicKey(rawRepresentation: keyBytes(publicKeyVariable))
    case ("sign", 4), ("verify", 4):
        let release = try Release(tag: args[1], buildText: args[2], path: args[3])
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: keyBytes(publicKeyVariable))
        if args[0] == "sign" {
            try sign(release, publicKey: key)
        } else {
            try verify(release, publicKey: key)
        }
    default:
        throw SigningError(usage)
    }
}

do {
    try run(Array(CommandLine.arguments.dropFirst()))
} catch let error as SigningError {
    FileHandle.standardError.write(Data((error.message + "\n").utf8))
    exit(1)
} catch {
    // Never emit localized errors that could include input data or paths.
    FileHandle.standardError.write(Data("Update signing tool failed (invalid data, read error, or output already exists).\n".utf8))
    exit(1)
}
