import Foundation
import Observation

enum TerminalAssistantTransport: String {
    case local = "local shell", ssh = "SSH", docker = "Docker exec", mosh = "Mosh", telnet = "Telnet", serial = "serial"

    var symbol: String {
        switch self {
        case .local: "terminal"
        case .ssh, .docker: "server.rack"
        case .mosh: "antenna.radiowaves.left.and.right"
        case .telnet: "network"
        case .serial: "cable.connector"
        }
    }
}

enum TerminalAssistantMode: Equatable {
    case suggestions, ask, automaticReadOnly, connectionReadOnly

    var title: LocalizedStringResource {
        switch self {
        case .suggestions: "仅建议"
        case .ask: "逐项询问"
        case .automaticReadOnly: "只读自动执行"
        case .connectionReadOnly: "已授权只读项"
        }
    }

    var icon: String {
        switch self {
        case .suggestions: "text.bubble"
        case .ask: "hand.raised"
        case .automaticReadOnly: "checkmark.shield"
        case .connectionReadOnly: "lock.shield"
        }
    }
}

@MainActor @Observable
final class TerminalAssistantSession {
    enum ActionState {
        case reviewing, awaitingApproval, running, denied, unavailable, failed, blocked
        case reviewUnavailable(AIServiceError)
        case containers(TerminalAssistantTools.RunningContainers)
        case result(TerminalCommandResult)
    }

    enum ApprovalRequirement: Equatable {
        case reviewer, manualMode, executionScope
    }

    struct Turn: Identifiable {
        let id = UUID()
        let question: String?
        let usedExcerpt: Bool
        let step: Int
        var answer = ""
        var drafts: [String] = []
        var action: TerminalAssistantAction?
        var actionState: ActionState?
        var review: TerminalCommandReview?
        var approvalRequirement: ApprovalRequirement?
        var failure: AIServiceError?
        var retrying = false
        var cancelled = false

        /// Send all captured text for the latest authorized result. The executor marks incomplete captures.
        fileprivate var feedbackOutput: String? {
            guard case let .result(result) = actionState, !result.stdout.isEmpty || !result.stderr.isEmpty else { return nil }
            return [result.stdout.isEmpty ? nil : "stdout:\n\(result.stdout)", result.stderr.isEmpty ? nil : "stderr:\n\(result.stderr)"]
                .compactMap { $0 }.joined(separator: "\n\n")
        }
    }

    private struct HistoryEntry: Encodable {
        let question: String
        let answer: String
    }

    private struct Evidence: Encodable {
        let operation: String
        let observation: String
        var argv: [String]?
        var approvedOutput: String?
        var outputExcerpted: Bool?
        let doNotRepeat: Bool
    }

    private struct TerminalContext: Encodable {
        let scope = "currentPaneOnly"
        let transport: String
        let platform: String
    }

    private struct Payload: Encodable {
        let terminalContext: TerminalContext
        let language: String
        var availableActions: [String]
        let automaticReadOnly: Bool
        var conversation: [HistoryEntry]
        let question: String
        let approvedTerminalExcerpt: String?
        var earlierStepMetadata: [Evidence]
        let approvedEvidence: Evidence?
    }

    private struct ReviewPayload: Encodable {
        let connection: String
        let platform: String
        let language: String
        let command: TerminalAssistantCommand
    }

    private struct Investigation {
        let question: String
        let transport: TerminalAssistantTransport
        let platform: TerminalAIPlatform
        let tools: TerminalAssistantTools?
        let target: AIGenerationTarget
        let language: String
        let history: [HistoryEntry]
        var metadata: [Evidence] = []
        var attempted: Set<[String]> = []

        func restrictedCommand(_ command: TerminalAssistantCommand) -> TerminalAssistantCommand? {
            TerminalReadOnlyInspection.restricted(command, question: question, transport: transport, platform: platform)
        }

        func operationKey(_ action: TerminalAssistantAction) -> [String] {
            guard let command = action.command else { return [] }
            guard let argv = restrictedCommand(command)?.argv, let end = argv.firstIndex(of: "--") else { return command.argv }
            return Array(argv[...end]) + argv.suffix(from: end + 1).sorted()
        }
    }

    private struct PlanRequest {
        let turn: UUID
        let task: Investigation
        let payload: Payload
    }

    private struct Approval {
        let turn: UUID
        let action: TerminalAssistantAction
        let tools: TerminalAssistantTools
        let target: AIGenerationTarget
        let review: TerminalCommandReview?
    }

    private struct ReadGrant {
        let scope: UInt64
        let revision: UUID
    }

    static let maxSteps = 6
    private(set) var isPresented = false
    var question = ""
    var reduceMotion = false
    private(set) var excerpt: String?
    private(set) var sharesTerminalViewport = false
    private(set) var turns: [Turn] = []
    private(set) var mode: TerminalAssistantMode = .automaticReadOnly
    var isWorking: Bool { pendingID != nil }
    var isAwaitingApproval: Bool { approval != nil }
    var isBusy: Bool { isWorking || isAwaitingApproval }
    private var job: Task<Void, Never>?
    private var pendingID: UUID?
    private var approval: Approval?
    private var grant: ReadGrant?
    private var providerRevision: UUID?
    private var investigation: Investigation?
    private var failedPlan: PlanRequest?

    func open() { isPresented = true }

    func close() {
        suspend()
        isPresented = false
    }

    func suspend() {
        stop()
        excerpt = nil
        sharesTerminalViewport = false
        revokeReadGrant()
    }

    func reset() {
        suspend()
        turns.removeAll()
        question = ""
        providerRevision = nil
    }

    func setApprovalMode(_ mode: TerminalAssistantMode) {
        guard !isBusy, mode != .connectionReadOnly else { return }
        if self.mode != mode { failedPlan = nil }
        grant = nil
        self.mode = mode
    }

    func attach(_ text: String?) {
        guard !isBusy else { return }
        excerpt = text.flatMap { AIReviewedText.accepts($0) ? $0 : nil }
    }

    func setViewportSharing(_ enabled: Bool, using store: AIServiceStore) {
        if !enabled { sharesTerminalViewport = false; return }
        guard isPresented, !isBusy, let target = store.generationTarget() else { return }
        prepareProvider(target)
        sharesTerminalViewport = true
    }

    func stop() {
        if let approval { mutate(approval.turn) { $0.actionState = .denied } }
        if let pendingID {
            mutate(pendingID) { $0.cancelled = true; $0.retrying = false; $0.actionState = nil }
        }
        investigation = nil
        failedPlan = nil
        approval = nil
        pendingID = nil
        job?.cancel()
        job = nil
    }

    func send(platform: TerminalAIPlatform, transport: TerminalAssistantTransport, tools: TerminalAssistantTools?,
              visibleTerminal: String?, chinese: Bool, using store: AIServiceStore) {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPresented, !isBusy, AIReviewedText.accepts(text), let target = store.generationTarget() else { return }
        prepareProvider(target)
        let boundTools = tools.flatMap { $0.transport == transport ? $0 : nil }
        if let grant, grant.scope != boundTools?.scope || boundTools?.isAvailable() != true { revokeReadGrant() }
        let task = Investigation(question: text, transport: transport, platform: platform, tools: boundTools, target: target,
                                 language: chinese ? "Simplified Chinese" : "English", history: recentHistory())
        question = ""
        let terminal = excerpt ?? sharedViewport(visibleTerminal)
        excerpt = nil
        request(task, step: 1, terminal: terminal, evidence: nil, using: store)
    }

    private func recentHistory() -> [HistoryEntry] {
        var question: String?
        var privateExcerpt = false
        var entries: [HistoryEntry] = []
        for turn in turns {
            if let origin = turn.question { question = origin; privateExcerpt = false }
            privateExcerpt = privateExcerpt || turn.usedExcerpt
            guard let origin = question, !privateExcerpt, turn.action == nil, turn.failure == nil,
                  !turn.cancelled, !turn.answer.isEmpty else { continue }
            entries.append(.init(question: Self.prefix(origin, bytes: 384), answer: Self.prefix(turn.answer, bytes: 768)))
            question = nil
        }
        return Array(entries.suffix(3))
    }

    func canContinue(_ turn: Turn) -> Bool {
        guard isPresented, !isBusy, !turn.cancelled, turn.step <= Self.maxSteps,
              turns.last?.id == turn.id, let task = investigation, task.tools?.isAvailable() == true else { return false }
        switch turn.actionState {
        case .containers, .failed, .denied, .blocked, .reviewUnavailable: return true
        default: return false
        }
    }

    func continueInvestigation(_ id: UUID, visibleTerminal: String?, using store: AIServiceStore) {
        guard let turn = turns.last, turn.id == id, canContinue(turn) else { return }
        if advance(turn, terminal: excerpt ?? sharedViewport(visibleTerminal), using: store) { excerpt = nil }
    }

    @discardableResult
    private func advance(_ turn: Turn, terminal: String?, using store: AIServiceStore) -> Bool {
        guard isPresented, !isBusy, !turn.cancelled, turn.step <= Self.maxSteps, turns.last?.id == turn.id,
              var task = investigation, task.tools?.isAvailable() == true, let action = turn.action,
              store.permitsGeneration(task.target) else { return false }
        let observation: String
        switch turn.actionState {
        case .result(let result):
            observation = "exit_status: \(result.exitStatus); stdout_limited: \(result.stdoutLimited); stderr_limited: \(result.stderrLimited)"
        case .containers(let result):
            observation = "running_container_count_observed: \(result.rows.count); limited: \(result.limited)"
        case .failed: observation = "auxiliary operation failed without usable output or a confirmed exit status"
        case .denied: observation = "user denied the operation; do not repeat it or route around the denial"
        case .blocked: observation = "independent review blocked the operation; choose a different, safer approach"
        case .reviewUnavailable: observation = "independent review was unavailable; this command did not execute"
        default: return false
        }
        task.attempted.insert(task.operationKey(action))
        let reference = Self.prefix(action.reference, bytes: 768)
        let evidence = Evidence(operation: reference, observation: observation, argv: action.command?.argv,
                                approvedOutput: turn.feedbackOutput, doNotRepeat: true)
        request(task, step: turn.step + 1, terminal: terminal, evidence: evidence, using: store)
        return true
    }

    private func request(_ task: Investigation, step: Int, terminal: String?, evidence: Evidence?, using store: AIServiceStore) {
        let offered = mode != .suggestions && step <= Self.maxSteps && task.tools?.isAvailable() == true ? task.tools?.offers ?? [] : []
        let terminalContext = TerminalContext(transport: task.transport.rawValue, platform: task.platform.modelContext)
        let payload = Payload(terminalContext: terminalContext, language: task.language, availableActions: offered,
                              automaticReadOnly: mode == .automaticReadOnly && task.transport == .ssh && task.platform.supportsGNUInspection,
                              conversation: task.history, question: task.question, approvedTerminalExcerpt: terminal,
                              earlierStepMetadata: task.metadata, approvedEvidence: evidence)
        let turn = Turn(question: step == 1 ? task.question : nil, usedExcerpt: terminal != nil, step: step)
        turns.append(turn)
        if turns.count > 32 { turns.removeFirst(turns.count - 32) }
        runPlanner(.init(turn: turn.id, task: task, payload: payload), using: store)
    }

    func canRetryAnalysis(_ turn: Turn) -> Bool {
        isPresented && !isBusy && turn.failure != nil && turns.last?.id == turn.id && failedPlan?.turn == turn.id
    }

    func retryAnalysis(_ id: UUID, using store: AIServiceStore) {
        guard let turn = turns.last, turn.id == id, canRetryAnalysis(turn), let plan = failedPlan,
              store.permitsGeneration(plan.task.target), plan.task.tools?.isAvailable() != false else { return }
        mutate(id) { $0.failure = nil }
        runPlanner(plan, using: store)
    }

    private func runPlanner(_ plan: PlanRequest, using store: AIServiceStore) {
        var task = plan.task
        if var previous = plan.payload.approvedEvidence {
            previous.argv = nil
            if let output = previous.approvedOutput, output.utf8.count > 4096 {
                previous.approvedOutput = Self.prefix(output, bytes: 4096)
                previous.outputExcerpted = true
            }
            task.metadata.append(previous)
        }
        investigation = task
        failedPlan = nil
        pendingID = plan.turn
        job = Task { [weak self] in
            guard let self else { return }
            let id = plan.turn
            do {
                let reply = try await self.planReply(plan, using: store)
                let restricted = plan.payload.automaticReadOnly ? reply.action?.command.flatMap(task.restrictedCommand) : nil
                let action = restricted.map(TerminalAssistantAction.command) ?? reply.action
                self.mutate(id) { $0.retrying = false }
                try await self.reveal(reply.answer, id: id)
                try Task.checkCancellation()
                guard self.pendingID == id, store.permitsGeneration(task.target) else { throw CancellationError() }
                self.mutate(id) { $0.drafts = reply.drafts; $0.action = action }
                guard let action, let tools = task.tools else { self.finish(id) { _ in }; return }
                guard tools.isAvailable() else { self.finish(id) { $0.actionState = .unavailable }; return }
                var review: TerminalCommandReview?
                if let command = action.command {
                    self.mutate(id) { $0.actionState = .reviewing }
                    do {
                        review = try await Self.review(command, for: task, using: store)
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        let reason = error as? AIServiceError ?? .network
                        self.finish(id) { $0.actionState = .reviewUnavailable(reason) }
                        return
                    }
                }
                try Task.checkCancellation()
                guard self.pendingID == id, store.permitsGeneration(task.target), tools.isAvailable() else { throw CancellationError() }
                if review?.recommendation == .block {
                    self.finish(id) { $0.review = review; $0.actionState = .blocked }
                    return
                }
                let pending = Approval(turn: id, action: action, tools: tools, target: task.target, review: review)
                let scopedNativeRead = action == .listRunningContainers && plan.payload.approvedTerminalExcerpt == nil
                    && self.grant?.scope == tools.scope && self.grant?.revision == task.target.revision
                if (restricted != nil && review?.recommendation == .noAdditionalRiskFound) || scopedNativeRead {
                    self.finish(id) { $0.review = review }
                    self.execute(pending, using: store)
                } else {
                    let requirement = review.map { verdict -> ApprovalRequirement in
                        if verdict.recommendation == .confirm { return .reviewer }
                        return self.mode == .ask ? .manualMode : .executionScope
                    }
                    self.finish(id) {
                        $0.review = review
                        $0.approvalRequirement = requirement
                        $0.actionState = .awaitingApproval
                    }
                    self.approval = pending
                }
            } catch is CancellationError {
                self.finish(id) { $0.retrying = false; $0.cancelled = true; $0.actionState = nil }
            } catch {
                guard self.pendingID == id, store.permitsGeneration(task.target), task.tools?.isAvailable() != false else {
                    self.finish(id) { $0.retrying = false; $0.cancelled = true }
                    return
                }
                self.failedPlan = plan
                self.finish(id) { $0.retrying = false; $0.failure = error as? AIServiceError ?? .network }
            }
        }
    }

    private func requestPlanReply(_ plan: PlanRequest, input: String, offered: [String], note: String,
                                  using store: AIServiceStore) async throws -> TerminalAssistantReply {
        try Task.checkCancellation()
        guard pendingID == plan.turn, store.permitsGeneration(plan.task.target), plan.task.tools?.isAvailable() != false else {
            throw CancellationError()
        }
        let output = try await store.generate(plan.task.target, instructions: TerminalAssistantReply.instructions + note,
                                              reviewedText: input, structuredJSON: true, outputBudget: .terminalPlan)
        try Task.checkCancellation()
        return try TerminalAssistantReply.parse(output, offered: offered)
    }

    private func planReply(_ plan: PlanRequest, using store: AIServiceStore) async throws -> TerminalAssistantReply {
        var payload = plan.payload
        var input = try Self.encodePlan(payload)
        var note = ""
        var repairedDuplicate = false
        var retriedFailure = false
        while true {
            let reply: TerminalAssistantReply
            do {
                reply = try await requestPlanReply(plan, input: input, offered: payload.availableActions, note: note, using: store)
            } catch let error as AIServiceError where !retriedFailure && Self.retryableAnalysis(error) {
                retriedFailure = true
                mutate(plan.turn) { $0.retrying = true }
                if error == .timedOut || error == .network { try await Task.sleep(for: .milliseconds(400)) }
                note += "\nRetrying the same analysis. Return only one valid JSON object with a short answer and an allowed action or null."
                continue
            }
            guard let action = reply.action, plan.task.attempted.contains(plan.task.operationKey(action)) else { return reply }
            if !repairedDuplicate {
                repairedDuplicate = true
                note = "\nThe previous proposal matched an already attempted operation and was not executed. Use that evidence. Pick one genuinely different check only if essential, or finish with action:null."
            } else {
                payload.availableActions = []
                input = try Self.encodePlan(payload)
                note = "\nNo more commands are allowed. Return action:null and summarize what the existing evidence shows."
            }
        }
    }

    private static func retryableAnalysis(_ error: AIServiceError) -> Bool {
        switch error {
        case .malformed, .generationEmpty, .generationTruncated, .timedOut, .network: true
        case .http(let status): (500...599).contains(status)
        default: false
        }
    }

    private static func encodePlan(_ payload: Payload) throws -> String {
        var compact = payload
        var input = try encode(compact)
        // Keep the live question, latest evidence and all operation references. Evict only optional older context.
        for index in compact.earlierStepMetadata.indices where input.utf8.count > AITextDraftClient.maxTerminalInputBytes {
            guard compact.earlierStepMetadata[index].approvedOutput != nil else { continue }
            compact.earlierStepMetadata[index].approvedOutput = nil
            compact.earlierStepMetadata[index].outputExcerpted = true
            input = try encode(compact)
        }
        while input.utf8.count > AITextDraftClient.maxTerminalInputBytes && !compact.conversation.isEmpty {
            compact.conversation.removeFirst()
            input = try encode(compact)
        }
        return input
    }

    private static func review(_ command: TerminalAssistantCommand, for task: Investigation,
                               using store: AIServiceStore) async throws -> TerminalCommandReview {
        let request = ReviewPayload(connection: task.transport.rawValue, platform: task.platform.modelContext,
                                    language: task.language, command: command)
        let input = try encode(request)
        func attempt(retry: Bool) async throws -> TerminalCommandReview {
            try Task.checkCancellation()
            guard task.tools?.isAvailable() == true, store.permitsGeneration(task.target) else { throw CancellationError() }
            let instructions = TerminalCommandReview.instructions + (retry
                ? "\nThe previous response was not usable. Return the two-field JSON object now, with a single verdict and no surrounding text." : "")
            let result = try await store.generate(task.target, instructions: instructions, reviewedText: input,
                                                  structuredJSON: true, outputBudget: .commandReview)
            return try TerminalCommandReview.parse(result)
        }

        do { return try await attempt(retry: false) }
        catch let error as AIServiceError where [.malformed, .generationEmpty, .generationTruncated].contains(error) {
            // Retry the same review once. Never reinterpret an absent or negative verdict as permission.
            return try await attempt(retry: true)
        }
    }

    func deny(_ id: UUID) {
        guard approval?.turn == id else { return }
        approval = nil
        mutate(id) { $0.actionState = .denied }
    }

    func approve(_ id: UUID, forConnection: Bool, using store: AIServiceStore) {
        guard let approval, approval.turn == id, isPresented, !isWorking, mode != .suggestions,
              !forConnection || approval.action == .listRunningContainers else { return }
        if approval.action.command != nil {
            guard let review = approval.review, review.recommendation != .block else { return }
        }
        self.approval = nil
        execute(approval, forConnection: forConnection, using: store)
    }

    private func execute(_ approval: Approval, forConnection: Bool = false, using store: AIServiceStore) {
        let id = approval.turn
        guard isPresented, !isWorking, turns.last?.id == id, mode != .suggestions else { return }
        guard store.permitsGeneration(approval.target), approval.tools.isAvailable() else {
            revokeReadGrant()
            mutate(id) { $0.actionState = .unavailable }
            return
        }
        if forConnection {
            grant = ReadGrant(scope: approval.tools.scope, revision: approval.target.revision)
            mode = .connectionReadOnly
        }
        pendingID = id
        mutate(id) { $0.actionState = .running }
        job = Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard store.permitsGeneration(approval.target), approval.tools.isAvailable() else { throw CancellationError() }
                let output: ActionState
                switch approval.action {
                case .listRunningContainers:
                    guard let list = approval.tools.listRunningContainers else { throw CancellationError() }
                    output = .containers(try await list())
                case .command(let command): output = .result(try await approval.tools.runCommand(command))
                }
                try Task.checkCancellation()
                guard store.permitsGeneration(approval.target), approval.tools.isAvailable() else { throw CancellationError() }
                guard let self, self.pendingID == id else { return }
                self.finish(id) { $0.actionState = output }
                if case .result = output, let turn = self.turns.last, turn.id == id {
                    // This exact command's approval covered its bounded result, not a new viewport capture.
                    self.advance(turn, terminal: nil, using: store)
                }
            } catch is CancellationError {
                self?.finish(id) { $0.actionState = .unavailable }
            } catch {
                self?.finish(id) { $0.actionState = .failed }
            }
        }
    }

    private func prepareProvider(_ target: AIGenerationTarget) {
        if let providerRevision, providerRevision != target.revision { reset() }
        providerRevision = target.revision
    }

    private func sharedViewport(_ text: String?) -> String? {
        guard sharesTerminalViewport, let text, AIReviewedText.accepts(text) else { return nil }
        return text
    }

    private func revokeReadGrant() {
        grant = nil
        if mode == .connectionReadOnly { mode = .ask }
    }

    private func reveal(_ text: String, id: UUID) async throws {
        let batch = max(1, (text.count + 63) / 64)
        var end = text.startIndex
        while end < text.endIndex {
            try Task.checkCancellation()
            guard pendingID == id else { throw CancellationError() }
            end = reduceMotion ? text.endIndex : text.index(end, offsetBy: batch, limitedBy: text.endIndex) ?? text.endIndex
            mutate(id) { $0.answer = String(text[..<end]) }
            if end < text.endIndex { try await Task.sleep(for: .milliseconds(24)) }
        }
    }

    private func mutate(_ id: UUID, update: (inout Turn) -> Void) {
        guard let index = turns.lastIndex(where: { $0.id == id }) else { return }
        update(&turns[index])
    }

    private func finish(_ id: UUID, update: (inout Turn) -> Void) {
        guard pendingID == id else { return }
        mutate(id, update: update)
        pendingID = nil
        job = nil
    }

    private static func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private nonisolated static func prefix(_ text: String, bytes: Int) -> String {
        var size = 0
        return String(text.prefix { character in
            size += String(character).utf8.count
            return size <= bytes
        })
    }
}
