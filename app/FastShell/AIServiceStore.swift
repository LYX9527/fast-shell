import Foundation
import Security
import SwiftUI

// Metadata records whether a key was saved but never contains the key. The Keychain item
// also carries the provider + endpoint binding, so edited or stale metadata cannot redirect it.
protocol AIServiceVault: Sendable {
    func read(id: UUID, scope: String) throws -> String?
    func save(_ key: String, id: UUID, scope: String) throws
    func remove(id: UUID) throws
}

struct AIServiceKeychain: AIServiceVault {
    private struct Credential: Codable {
        let scope: String
        let key: String
    }

    private func attributes(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.fastshell.workbench.ai-services.v1",
         kSecAttrAccount as String: id.uuidString,
         kSecAttrSynchronizable as String: false]
    }

    func read(id: UUID, scope: String) throws -> String? {
        var query = attributes(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = KeychainInteraction.serialized { SecItemCopyMatching(query as CFDictionary, &value) }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data, data.count <= 65_536,
              let item = try? JSONDecoder().decode(Credential.self, from: data) else { throw AIServiceError.vault }
        guard item.scope.utf8.elementsEqual(scope.utf8) else { return nil }
        return item.key
    }

    func save(_ key: String, id: UUID, scope: String) throws {
        guard AIEndpoint.acceptsKey(key) else { throw AIServiceError.invalidKey }
        let query = attributes(id)
        let bytes = try JSONEncoder().encode(Credential(scope: scope, key: key))
        let values = [kSecValueData as String: bytes]
        let status = KeychainInteraction.serialized {
            let update = SecItemUpdate(query as CFDictionary, values as CFDictionary)
            if update == errSecItemNotFound {
                return SecItemAdd(query.merging(values) { lhs, _ in lhs } as CFDictionary, nil)
            }
            return update
        }
        guard status == errSecSuccess else { throw AIServiceError.vault }
    }

    func remove(id: UUID) throws {
        let status = KeychainInteraction.serialized { SecItemDelete(attributes(id) as CFDictionary) }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AIServiceError.vault }
    }
}

struct AIGenerationTarget: Sendable {
    let profile: AIServiceProfile
    let revision: UUID
}

/// Local configuration only. Neither Model List access nor generation permissions are inferred here.
enum AIGenerationBlocker: Equatable {
    case unreadable, disabled, missingDefault, invalidEndpoint, missingKey(String), missingModel(String)
}

enum AIGenerationReadiness {
    case blocked(AIGenerationBlocker)
    case ready(AIGenerationTarget)
}

@MainActor final class AIServiceStore: ObservableObject {
    private struct Settings: Codable {
        var enabled = false
        var preferredID: UUID?
        var profiles: [AIServiceProfile] = []
    }

    static let shared = AIServiceStore()
    static let defaultsKey = "workbench.ai.services.v1"
    private static let maxProfiles = 24
    private static let maxBytes = 128 * 1024
    @Published private var settings = Settings()
    // Includes key rotation, even when the persisted profile metadata did not change.
    private(set) var configurationRevision = UUID()
    // Deliberately not persisted: an app restart or any service edit ends consent.
    @Published private(set) var terminalErrorApproval: TerminalErrorAIApproval?
    private var terminalErrorJob: Task<TerminalErrorAIRecipe?, Error>?
    private var terminalErrorJobIsAutomatic = false
    private var terminalErrorStarts: [ContinuousClock.Instant] = []
    private let defaults: UserDefaults
    private let vault: any AIServiceVault
    let unreadable: Bool

    var enabled: Bool { settings.enabled }
    var profiles: [AIServiceProfile] { settings.profiles }
    var preferredID: UUID? { settings.preferredID }

    init(defaults: UserDefaults = .standard, vault: any AIServiceVault = AIServiceKeychain()) {
        self.defaults = defaults
        self.vault = vault
        if let raw = defaults.object(forKey: Self.defaultsKey) {
            if let data = raw as? Data, data.count <= Self.maxBytes,
               let decoded = try? JSONDecoder().decode(Settings.self, from: data),
               decoded.profiles.count <= Self.maxProfiles,
               decoded.profiles.allSatisfy({ (try? $0.normalized()) == $0 }),
               Set(decoded.profiles.map(\.id)).count == decoded.profiles.count,
               decoded.preferredID.map({ id in decoded.profiles.contains { $0.id == id } }) ?? true {
                settings = decoded
                unreadable = false
            } else { unreadable = true }
        } else { unreadable = false }
    }

    func setEnabled(_ enabled: Bool) throws {
        var next = settings
        next.enabled = enabled
        try write(next)
    }

    func setPreferred(_ id: UUID) throws {
        guard profile(id) != nil else { throw AIServiceError.invalidProfile }
        var next = settings
        next.preferredID = id
        try write(next)
    }

    func profile(_ id: UUID) -> AIServiceProfile? { settings.profiles.first { $0.id == id } }

    @discardableResult
    func save(_ draft: AIServiceProfile, proposedKey: String) throws -> AIServiceProfile {
        var saved = try draft.normalized()
        guard let scope = saved.credentialScope else { throw AIServiceError.invalidEndpoint }
        let previous = profile(saved.id)
        let scopeChanged = previous?.credentialScope.utf8Equals(scope) != true
        let replacing = !proposedKey.isEmpty
        if replacing && !AIEndpoint.acceptsKey(proposedKey) { throw AIServiceError.invalidKey }
        saved.hasKey = replacing || (!scopeChanged && previous?.hasKey == true)
        var next = settings
        if let index = next.profiles.firstIndex(where: { $0.id == saved.id }) { next.profiles[index] = saved }
        else {
            guard next.profiles.count < Self.maxProfiles else { throw AIServiceError.tooManyProfiles }
            next.profiles.append(saved)
        }
        let encoded = try encode(next) // Validate metadata before mutating the vault.
        if replacing { try vault.save(proposedKey, id: saved.id, scope: scope) }
        else if scopeChanged && previous?.hasKey == true { try vault.remove(id: saved.id) }
        write(next, encoded: encoded)
        return saved
    }

    @discardableResult
    func clearKey(for id: UUID) throws -> AIServiceProfile {
        guard let index = settings.profiles.firstIndex(where: { $0.id == id }) else { throw AIServiceError.invalidProfile }
        var next = settings
        next.profiles[index].hasKey = false
        let encoded = try encode(next)
        try vault.remove(id: id)
        write(next, encoded: encoded)
        return next.profiles[index]
    }

    func remove(_ id: UUID) throws {
        guard let existing = profile(id) else { throw AIServiceError.invalidProfile }
        var next = settings
        next.profiles.removeAll { $0.id == id }
        if next.preferredID == id { next.preferredID = nil }
        let encoded = try encode(next)
        if existing.hasKey { try vault.remove(id: id) }
        write(next, encoded: encoded)
    }

    /// Persist only the explicitly selected or entered model. Do not save unrelated form edits,
    /// change the default, touch the Keychain, or make a service request.
    @discardableResult
    func applyModel(_ model: String, to id: UUID, expectedScope: String) throws -> AIServiceProfile {
        guard !unreadable, let index = settings.profiles.firstIndex(where: { $0.id == id }),
              settings.profiles[index].credentialScope.utf8Equals(expectedScope) else { throw AIServiceError.invalidProfile }
        guard !model.isEmpty, model.utf8.elementsEqual(model.trimmingCharacters(in: .whitespacesAndNewlines).utf8),
              AIEndpoint.isSafeLabel(model, max: 512) else { throw AIServiceError.invalidProfile }
        var next = settings
        if !next.profiles[index].model.utf8.elementsEqual(model.utf8) {
            next.profiles[index].model = model
            try write(next)
        }
        return next.profiles[index]
    }

    var generationReadiness: AIGenerationReadiness {
        guard !unreadable else { return .blocked(.unreadable) }
        guard enabled else { return .blocked(.disabled) }
        guard let profile = preferredID.flatMap(profile) else { return .blocked(.missingDefault) }
        guard profile.endpoint != nil else { return .blocked(.invalidEndpoint) }
        guard profile.hasKey || profile.provider == .compatible else { return .blocked(.missingKey(profile.name)) }
        guard !profile.model.isEmpty else { return .blocked(.missingModel(profile.name)) }
        return .ready(AIGenerationTarget(profile: profile, revision: configurationRevision))
    }

    func generationTarget() -> AIGenerationTarget? {
        if case let .ready(target) = generationReadiness { return target }
        return nil
    }

    func permitsGeneration(_ target: AIGenerationTarget) -> Bool {
        guard let current = generationTarget() else { return false }
        return current.revision == target.revision && current.profile == target.profile
    }

    func approveTerminalErrors(for target: AIGenerationTarget) {
        guard terminalErrorApproval == nil, permitsGeneration(target) else { return }
        terminalErrorApproval = TerminalErrorAIApproval(target: target)
    }

    func revokeTerminalErrors() {
        if terminalErrorJobIsAutomatic { terminalErrorJob?.cancel() }
        if terminalErrorApproval != nil { terminalErrorApproval = nil }
    }

    func permitsTerminalErrors(_ approval: TerminalErrorAIApproval) -> Bool {
        terminalErrorApproval?.id == approval.id && permitsGeneration(approval.target)
    }

    func analyzeTerminalError(_ category: TerminalErrorCategory, approval: TerminalErrorAIApproval) async throws -> TerminalErrorAIRecipe? {
        try await analyzeTerminalError(category, target: approval.target, approval: approval)
    }

    /// A single explicit request, not approval for any future terminal error.
    func analyzeTerminalError(_ category: TerminalErrorCategory, requestedFor target: AIGenerationTarget) async throws -> TerminalErrorAIRecipe? {
        try await analyzeTerminalError(category, target: target, approval: nil)
    }

    private func analyzeTerminalError(_ category: TerminalErrorCategory, target: AIGenerationTarget,
                                      approval: TerminalErrorAIApproval?) async throws -> TerminalErrorAIRecipe? {
        let isAuthorized = { approval.map(self.permitsTerminalErrors) ?? self.permitsGeneration(target) }
        try Task.checkCancellation()
        guard isAuthorized() else { throw CancellationError() }
        let now = ContinuousClock.now
        terminalErrorStarts.removeAll { now - $0 >= .seconds(60) }
        guard terminalErrorJob == nil, terminalErrorStarts.count < 3 else { throw TerminalErrorAILimit.rateLimited }
        terminalErrorStarts.append(now)
        let job = Task {
            try Task.checkCancellation()
            guard isAuthorized() else { throw CancellationError() }
            let reply = try await generate(target, instructions: TerminalErrorAIRecipe.instructions, reviewedText: category.rawValue)
            try Task.checkCancellation()
            guard isAuthorized() else { throw CancellationError() }
            return try TerminalErrorAIRecipe.parse(reply, for: category)
        }
        terminalErrorJob = job
        terminalErrorJobIsAutomatic = approval != nil
        defer { terminalErrorJob = nil; terminalErrorJobIsAutomatic = false }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    /// Runs one request on the approved target. For features that require a JSON object, pass
    /// `structuredJSON: true`; callers still validate the JSON and own any retry policy.
    func generate(_ target: AIGenerationTarget, instructions: String, reviewedText: String,
                  structuredJSON: Bool = false) async throws -> String {
        guard permitsGeneration(target) else { throw CancellationError() }
        let service = try await client(for: target.profile.id)
        try Task.checkCancellation()
        guard permitsGeneration(target) else { throw CancellationError() }
        let result = try await AITextDraftClient(service: service, provider: target.profile.provider, model: target.profile.model)
            .generate(instructions: instructions, reviewedText: reviewedText, structuredJSON: structuredJSON)
        guard permitsGeneration(target) else { throw CancellationError() }
        return result
    }

    /// Only invoked for an explicit service operation or independently approved error analysis.
    func client(for id: UUID) async throws -> AIServiceClient {
        guard !unreadable, let profile = profile(id), let scope = profile.credentialScope else {
            throw AIServiceError.invalidProfile
        }
        let key: String?
        if profile.hasKey {
            let vault = self.vault
            key = try await Task.detached(priority: .userInitiated) { try vault.read(id: id, scope: scope) }.value
            if key == nil { throw AIServiceError.noKey }
        } else { key = nil }
        try Task.checkCancellation()
        guard self.profile(id) == profile else { throw CancellationError() }
        return try AIServiceClient(profile: profile, key: key)
    }

    private func encode(_ next: Settings) throws -> Data {
        guard !unreadable, let encoded = try? JSONEncoder().encode(next), encoded.count <= Self.maxBytes else {
            throw AIServiceError.storage
        }
        return encoded
    }

    private func write(_ next: Settings) throws { write(next, encoded: try encode(next)) }
    private func write(_ next: Settings, encoded: Data) {
        terminalErrorJob?.cancel()
        revokeTerminalErrors()
        defaults.set(encoded, forKey: Self.defaultsKey)
        configurationRevision = UUID()
        settings = next
    }
}

private extension Optional where Wrapped == String {
    func utf8Equals(_ other: String) -> Bool { self?.utf8.elementsEqual(other.utf8) == true }
}
