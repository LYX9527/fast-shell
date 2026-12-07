import Combine
import CoreGraphics
import Foundation

/// Only a nonce crosses the launch API. The fixed Bash startup lives in the
/// native transport; generic OSC 133 and rendered prompt text are not authority.
struct IntegratedBashStartup {
    let token = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
}

/// A private line belongs to the app, not the PTY. Its lock outlives the view and
/// the transport, so switching terminals cannot silently change the destination.
@MainActor
final class TerminalPrivateInput: ObservableObject {
    static let shared = TerminalPrivateInput()
    private enum Phase { case idle, editing, reviewing, sealed }
    @Published private var phase: Phase = .idle
    private weak var owner: NativeTerminalSuggestions?

    var isLocked: Bool { phase != .idle }
    func canEdit(_ suggestions: NativeTerminalSuggestions) -> Bool { phase == .editing && owner === suggestions }
    func isReviewing(_ suggestions: NativeTerminalSuggestions) -> Bool { phase == .reviewing && owner === suggestions }

    func begin(_ suggestions: NativeTerminalSuggestions) -> Bool {
        if canEdit(suggestions) { return true }
        guard !isLocked else { return false }
        owner = suggestions
        phase = .editing
        return true
    }

    func review(_ suggestions: NativeTerminalSuggestions) {
        guard canEdit(suggestions) else { return }
        phase = .reviewing
    }

    func seal(owner suggestions: NativeTerminalSuggestions) {
        guard owner === suggestions else { return }
        seal()
    }

    func sealEditing() {
        guard phase == .editing else { return }
        seal()
    }

    private func seal() {
        guard phase == .editing || phase == .reviewing else { return }
        phase = .sealed
        owner?.discardLockedInput()
    }

    func cancel() {
        // Clear native IME composition on the original owner while the app is
        // still locked, even when Escape was pressed in a different terminal.
        guard isLocked else { return }
        seal()
        owner = nil
        phase = .idle
    }
}

@MainActor
final class NativeTerminalSuggestions: ObservableObject {
    enum Input {
        case text, returnKey, repeatedReturn, edit, other
        var isReturn: Bool { self == .returnKey || self == .repeatedReturn }
    }
    struct Candidate: Equatable {
        let command: String
        let prefix: String
        let serial: UInt64
    }
    struct Review: Identifiable, Equatable {
        let id = UUID()
        let serial: UInt64?
        let prompt: String
    }
    struct Diagnostic: Identifiable, Equatable {
        let id = UUID()
        let serial: UInt64
        let evidence: TerminalErrorEvidence
    }
    struct Annotation: Equatable {
        let diagnostic: Diagnostic
        let row: Int
        let right: CGRect
        let below: CGRect?
        let canAnalyze: Bool
        let canFill: Bool
    }
    struct TroubleshootingAnchor: Equatable {
        let id: UUID
        let status: UInt8
        let frame: CGRect
    }
    struct Capture: Equatable {
        var text = ""
        var offset = 0 // Character index, not a byte or scalar offset.
    }
    private struct Submitted {
        let serial: UInt64
        let command: String
        let time: ContinuousClock.Instant
        var probe: TerminalErrorProbe?
        var evidence: TerminalErrorEvidence?
    }

    @Published private(set) var clipPrefix = ""
    @Published private(set) var capture: Capture?
    @Published private(set) var candidate: Candidate?
    @Published private(set) var review: Review?
    @Published private(set) var connected = false
    @Published private(set) var insertedAI = false
    @Published private(set) var lostLocalInput = false
    var onDiscardPrivateComposition: (() -> Void)?
    private var token: String?
    private var latestSerial: UInt64 = 0
    private(set) var currentSerial: UInt64?
    private var line: String?
    private var history = TerminalSuggestionHistory()
    private var submitted: Submitted?
    private(set) var diagnostic: Diagnostic?
    @Published private(set) var annotation: Annotation?
    @Published private(set) var troubleshootingAnchor: TroubleshootingAnchor?

    func setTroubleshootingAnchor(_ value: TroubleshootingAnchor?) {
        if troubleshootingAnchor != value { troubleshootingAnchor = value }
    }
    private var knownDirectories: [String] = []
    private var automaticAttemptID: UUID?
    private var recentAutomaticErrors: [TerminalErrorCategory: ContinuousClock.Instant] = [:]
    private var blockedEnter = false
    private var adoptedDraft = false

    init(startup: IntegratedBashStartup? = nil) { token = startup?.token }

    var awaitingFirstPrompt: Bool { token != nil && !connected }

    func disable() {
        invalidate(clearLocal: true)
        resetEvidence()
        connected = false
        token = nil
        latestSerial = 0
    }

    /// No marker alone submits a command, collects a draft, or authorizes a request.
    func accepts(_ report: TerminalPromptReport) -> Bool {
        guard report.token == token, report.serial > latestSerial else { return false }
        latestSerial = report.serial
        return true
    }

    private func resetEvidence() {
        diagnostic = nil
        setAnnotation(nil)
        knownDirectories.removeAll()
        history = TerminalSuggestionHistory()
    }

    var submittedCommand: String? { submitted?.command }
    var submittedSerial: UInt64? { submitted?.serial }

    @discardableResult
    func ready(_ report: TerminalPromptReport, atValidCursor: Bool, submittedEchoVerified: Bool) -> Diagnostic? {
        invalidate(clearLocal: true, continuing: true)
        let previous = submitted
        submitted = nil
        guard atValidCursor else { return nil }
        if !connected { connected = true }
        currentSerial = report.serial
        line = ""
        defer { updateCandidate() }
        guard submittedEchoVerified, let previous, report.serial - 1 == previous.serial,
              ContinuousClock.now - previous.time <= .seconds(4) else { return nil }
        if report.status == 0 {
            if TerminalErrorProbe.simpleName(previous.command) { history.remember(previous.command) }
            if let directory = TerminalErrorProbe.knownDirectory(from: previous.command) {
                knownDirectories.removeAll { $0 == directory }
                knownDirectories.insert(directory, at: 0)
                if knownDirectories.count > TerminalSuggestionHistory.capacity { knownDirectories.removeLast() }
            }
            return nil
        }
        guard let evidence = previous.evidence ?? previous.probe?.completedMultiline,
              evidence.kind != .missingCommand || report.status == 127 else { return nil }
        if evidence.kind == .missingPath, let directory = TerminalErrorProbe.knownDirectory(from: previous.command) {
            knownDirectories.removeAll { $0 == directory }
        }
        let found = Diagnostic(serial: report.serial, evidence: evidence)
        diagnostic = found
        setAnnotation(nil)
        return found
    }

    func observe(_ output: [UInt8]) {
        guard let first = submitted, first.probe != nil, first.evidence == nil else { return }
        var next = first
        if ContinuousClock.now - first.time > .seconds(4) {
            // The exact-match local fixer has a short deadline. The completed
            // block can still be used for explicit troubleshooting after Bash returns.
            next.probe = nil
            submitted = next
            return
        }
        next.evidence = next.probe?.observe(output)
        if next.probe?.isExhausted == true { next.probe = nil }
        submitted = next
    }

    func invalidate(clearLocal: Bool, continuing: Bool = false) {
        if clearLocal && (!clipPrefix.isEmpty || capture != nil) { lostLocalInput = true }
        TerminalPrivateInput.shared.seal(owner: self)
        discardPrivateLine()
        candidate = nil
        insertedAI = false
        blockedEnter = false
        adoptedDraft = false
        line = nil
        currentSerial = nil
        if !continuing { submitted = nil }
    }

    private func discardPrivateLine() {
        clipPrefix = ""
        capture = nil
        review = nil
    }

    fileprivate func discardLockedInput() {
        discardPrivateLine()
        onDiscardPrivateComposition?()
    }

    func leavePane() {
        TerminalPrivateInput.shared.seal(owner: self)
        discardPrivateLine()
    }

    func dismissReview() {
        if TerminalPrivateInput.shared.isReviewing(self) { TerminalPrivateInput.shared.cancel() }
        else { review = nil }
    }

    func openReview(atVerifiedPrompt: Bool) {
        guard review == nil, !TerminalPrivateInput.shared.isLocked else { return }
        capture = nil
        clipPrefix = ""
        review = Review(serial: atVerifiedPrompt && line == "" ? currentSerial : nil, prompt: "")
    }

    func setAnnotation(_ next: Annotation?) {
        if annotation != next { annotation = next }
    }

    func canFill(_ error: Diagnostic) -> Bool {
        !TerminalPrivateInput.shared.isLocked && diagnostic == error && line == "" && currentSerial == error.serial
            && clipPrefix.isEmpty && capture == nil && review == nil
    }

    func dismissDiagnostic(_ error: Diagnostic) {
        guard diagnostic == error else { return }
        diagnostic = nil
        setAnnotation(nil)
    }

    func beginAutomaticError(_ error: Diagnostic) -> Bool {
        guard diagnostic == error, annotation?.diagnostic == error, currentSerial == error.serial,
              automaticAttemptID != error.id, error.evidence.replacement == nil,
              let category = error.evidence.analysisCategory else { return false }
        automaticAttemptID = error.id
        let now = ContinuousClock.now
        if let previous = recentAutomaticErrors[category], now - previous < .seconds(60) { return false }
        recentAutomaticErrors[category] = now
        return true
    }

    func reviewIsCurrent(_ request: Review, echoVerified: Bool) -> Bool {
        request.serial != nil && review == request && echoVerified && line == "" && currentSerial == request.serial
    }

    func fillDiagnostic(_ error: Diagnostic, recipe: TerminalErrorAIRecipe? = nil, echoVerified: Bool, send: ([UInt8]) -> Bool) -> Bool {
        guard echoVerified, canFill(error), recipe?.fits(error.evidence.analysisCategory) ?? true,
              let replacement = error.evidence.replacement ?? recipe?.command,
              TerminalSuggestionHistory.acceptsCommand(replacement), send(Array(replacement.utf8)) else { return false }
        dismissDiagnostic(error)
        track(Array(replacement.utf8), origin: .text, serial: error.serial)
        suppressAcceptanceReturn()
        return true
    }

    /// All ordinary terminal input is returned unchanged except the deliberate, reserved /ai syntax.
    /// Unknown edits keep their native Readline behavior, and we stop tracking that line.
    func process(_ bytes: [UInt8], origin: Input, normal: Bool, echoVerified: Bool, echoPending: Bool = false) -> [UInt8] {
        guard !bytes.isEmpty else { return [] }
        let privateInput = TerminalPrivateInput.shared
        if review != nil && origin.isReturn { return [] }
        lostLocalInput = false
        if privateInput.isLocked {
            guard privateInput.canEdit(self) else { return [] }
            guard normal, let serial = currentSerial, echoVerified else {
                invalidate(clearLocal: true)
                return []
            }
            if capture != nil {
                processCapture(bytes, origin: origin, serial: serial)
                return []
            }
        }
        let text = origin == .text ? Self.printable(bytes) : nil
        guard normal, let serial = currentSerial else {
            if currentSerial != nil { invalidate(clearLocal: true) }
            return bytes
        }

        if !clipPrefix.isEmpty {
            guard echoVerified else {
                let wasPrivate = privateInput.isLocked
                invalidate(clearLocal: true)
                return wasPrivate ? [] : bytes
            }
            if origin.isReturn && clipPrefix == "/ai" {
                guard origin == .returnKey else { return [] }
                clipPrefix = ""
                privateInput.review(self)
                review = Review(serial: serial, prompt: "")
                return []
            }
            if origin == .edit && (bytes == [127] || bytes == [8]) {
                if !privateInput.isLocked { clipPrefix.removeLast() }
                return []
            }
            if origin == .edit && (bytes == [3] || bytes == [27]) {
                if privateInput.isLocked { privateInput.cancel() }
                else { clipPrefix = "" }
                return []
            }
            if let text, reserve(clipPrefix + text) { return [] }
            // The exact prefix remains compatible with paths like /ai/file. Once
            // the separator starts a private requirement, no bytes take this path.
            if privateInput.isLocked && text?.first?.isWhitespace != false { return [] }
            let ordinary = Array(clipPrefix.utf8) + bytes
            if privateInput.isLocked { privateInput.cancel() }
            clipPrefix = ""
            track(ordinary, origin: origin == .text ? .text : .other, serial: serial)
            return ordinary
        }
        if let text, text.first == "/", line == "", echoVerified, reserve(text) { return [] }
        // A key used to accept a draft must not also submit it, including a held Return.
        if origin.isReturn && (blockedEnter || (adoptedDraft && origin == .repeatedReturn)) { return [] }
        // Return stays native. If input outran the echo, defer all evidence until
        // the renderer proves the exact submitted line and the next prompt arrives.
        if origin.isReturn && !echoVerified && !echoPending { invalidate(clearLocal: false) }
        else { track(bytes, origin: origin, serial: serial) }
        return bytes
    }

    /// Pasting a reserved request at a verified idle prompt opens the private line.
    /// Paste can never submit it or forward a private request to the PTY.
    func pastePrivate(_ text: String, echoVerified: Bool) -> Bool {
        let privateInput = TerminalPrivateInput.shared
        if privateInput.isLocked {
            guard privateInput.canEdit(self) else { return true }
            guard echoVerified else { invalidate(clearLocal: true); return true }
            if capture != nil {
                if let text = Self.printable(Array(text.utf8)) { addPrivateText(text) }
                return true
            }
            // A Paste never resolves an already-private prefix to a shell path.
            if let combined = Self.printable(Array((clipPrefix + text).utf8)) { _ = reserve(combined) }
            return true
        }
        let combined = clipPrefix + text
        guard TerminalSuggestionHistory.isAIRequest(combined) else { return false }
        guard line == "", echoVerified else { return true }
        if let request = Self.printable(Array(combined.utf8)) { _ = reserve(request) }
        return true
    }

    func expectedEcho() -> String? {
        // The anchor compares only the tracked printable prefix; out-of-scope edits deliberately return nil.
        currentSerial == nil ? nil : line
    }

    func draft(_ candidate: Candidate, echoVerified: Bool, send: ([UInt8]) -> Bool) -> Bool {
        guard !TerminalPrivateInput.shared.isLocked, echoVerified, clipPrefix.isEmpty, capture == nil, review == nil,
              currentSerial == candidate.serial, self.candidate == candidate, line == candidate.prefix else { return false }
        let suffix = Array(candidate.command.utf8.dropFirst(candidate.prefix.utf8.count))
        guard !suffix.isEmpty, Self.printable(suffix) != nil, send(suffix) else { return false }
        track(suffix, origin: .text, serial: candidate.serial)
        suppressAcceptanceReturn()
        return true
    }

    func insertAI(_ command: String, from request: Review, echoVerified: Bool, send: ([UInt8]) -> Bool) -> Bool {
        let bytes = Array(command.utf8)
        let privateInput = TerminalPrivateInput.shared
        guard !privateInput.isLocked || privateInput.isReviewing(self),
              let serial = request.serial, review == request, currentSerial == serial, line == "", echoVerified, clipPrefix.isEmpty, capture == nil,
              TerminalSuggestionHistory.acceptsCommand(command), Self.printable(bytes) != nil, send(bytes) else { return false }
        dismissReview()
        track(bytes, origin: .text, serial: serial)
        insertedAI = true
        suppressAcceptanceReturn()
        return true
    }

    private func suppressAcceptanceReturn() {
        adoptedDraft = true
        blockedEnter = true
        // Let the current event unwind; subsequent deliberate Return presses go to Readline.
        DispatchQueue.main.async { [weak self] in self?.blockedEnter = false }
    }

    private func reserve(_ text: String) -> Bool {
        if "/ai".hasPrefix(text) {
            if text == "/ai" && !TerminalPrivateInput.shared.begin(self) { return true }
            clipPrefix = text
            candidate = nil
            return true
        }
        guard let requirement = Self.aiRequirement(text) else { return false }
        guard TerminalPrivateInput.shared.begin(self) else { return true }
        clipPrefix = ""
        capture = Capture()
        addPrivateText(String(requirement))
        candidate = nil
        return true
    }

    private static func aiRequirement(_ text: String) -> Substring? {
        guard text.hasPrefix("/ai"), text.dropFirst(3).first?.isWhitespace == true else { return nil }
        return text.dropFirst(4)
    }

    private func addPrivateText(_ text: String) {
        guard var capture, capture.text.utf8.count + text.utf8.count <= 2048 else { return }
        var chars = Array(capture.text)
        chars.insert(contentsOf: text, at: capture.offset)
        capture.offset += text.count
        capture.text = String(chars)
        // Combining marks can join the previous grapheme.
        capture.offset = min(capture.offset, capture.text.count)
        self.capture = capture
    }

    private func processCapture(_ bytes: [UInt8], origin: Input, serial: UInt64) {
        guard var capture else { return }
        if origin.isReturn {
            guard origin == .returnKey else { return }
            self.capture = nil
            TerminalPrivateInput.shared.review(self)
            review = Review(serial: serial, prompt: capture.text)
            return
        }
        if origin == .text, let text = Self.printable(bytes) { addPrivateText(text); return }
        guard origin == .edit else { return }
        var chars = Array(capture.text)
        switch bytes {
        case [27], [3]: TerminalPrivateInput.shared.cancel(); updateCandidate(); return
        case [127], [8]: if capture.offset > 0 { capture.offset -= 1; chars.remove(at: capture.offset) }
        case [27, 91, 51, 126]: if capture.offset < chars.count { chars.remove(at: capture.offset) }
        case [1], [27, 91, 72]: capture.offset = 0
        case [5], [27, 91, 70]: capture.offset = chars.count
        case [27, 91, 68]: capture.offset = max(0, capture.offset - 1)
        case [27, 91, 67]: capture.offset = min(chars.count, capture.offset + 1)
        case [21]: chars.removeFirst(capture.offset); capture.offset = 0
        default: return
        }
        capture.text = String(chars)
        capture.offset = min(capture.offset, capture.text.count)
        self.capture = capture
    }

    private func track(_ bytes: [UInt8], origin: Input, serial: UInt64) {
        insertedAI = false
        if origin.isReturn, let line, !line.isEmpty {
            submitted = Submitted(serial: serial, command: line, time: .now, probe: TerminalErrorProbe(command: line, knownDirectories: knownDirectories))
            invalidate(clearLocal: false, continuing: true)
            return
        }
        if bytes.contains(10) || bytes.contains(13) || origin == .edit && bytes == [3] {
            invalidate(clearLocal: false)
            return
        }
        guard let old = line else { return }
        if origin == .edit && (bytes == [127] || bytes == [8]) {
            line = String(old.dropLast())
        } else if origin == .text, Self.trackable(bytes), old.utf8.count + bytes.count <= 203 {
            line = old + String(decoding: bytes, as: UTF8.self)
        } else { line = nil }
        updateCandidate()
    }

    private func updateCandidate() {
        if !clipPrefix.isEmpty || capture != nil || review != nil { candidate = nil; return }
        guard let currentSerial, let line else { candidate = nil; return }
        guard TerminalErrorProbe.simpleName(line) else { candidate = nil; return }
        let common = ["pwd", "ls", "git", "apt", "grep"]
        let value = history.bestCompletion(for: line) ?? common.first { !line.isEmpty && TerminalSuggestionHistory.extends($0, prefix: line) }
        candidate = value.map { Candidate(command: $0, prefix: line, serial: currentSerial) }
    }

    private static func trackable(_ bytes: [UInt8]) -> Bool {
        // Tracking the echoed text is not permission to suggest or insert it.
        // Completion and corrections still have their own narrower validators.
        bytes.allSatisfy { (32...126).contains($0) }
    }

    private static func printable(_ bytes: [UInt8]) -> String? {
        guard !bytes.isEmpty, let result = String(bytes: bytes, encoding: .utf8), result.unicodeScalars.allSatisfy({ scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .privateUse, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }) else { return nil }
        return result
    }
}
