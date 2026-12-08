import Foundation
import Observation

@MainActor @Observable
final class TerminalAssistantSession {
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
        var conversation: [HistoryEntry]
        let question: String
        let approvedTerminalExcerpt: String?
        var earlierStepMetadata: [Evidence]
        let approvedEvidence: Evidence?
    }

    private struct Investigation {
        let question: String
        let transport: TerminalAssistantTransport
        let platform: TerminalAIPlatform
        let tools: TerminalAssistantTools?
        let target: AIGenerationTarget
        let language: String
        let history: [HistoryEntry]
        let originalQuestion: String
        var reviewContext: [TerminalCommandReviewRequest.Entry]
        var metadata: [Evidence] = []
        var attempted: Set<[String]> = []

        func operationKey(_ action: TerminalAssistantAction) -> [String] { action.command?.argv ?? [] }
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
    }

    typealias Conversation = TerminalAssistantConversation<Turn>
    private static let sharedHistory = TerminalAssistantHistoryStore<Turn>(directory: URL.applicationSupportDirectory
        .appendingPathComponent("com.fastshell.workbench/TerminalAssistantHistory-v1", isDirectory: true))
    private let historyStore: TerminalAssistantHistoryStore<Turn>
    private let auditStore: TerminalCommandAudit
    private var historyScope: TerminalAssistantHistoryScope?
    private(set) var conversationID = UUID()
    private var historyRevision: UUID?
    private(set) var historyIssue: LocalizedStringResource?

    init(historyStore: TerminalAssistantHistoryStore<Turn>? = nil, auditStore: TerminalCommandAudit = .shared) {
        self.historyStore = historyStore ?? Self.sharedHistory
        self.auditStore = auditStore
    }

    static let maxSteps = 6
    private(set) var isPresented = false
    private(set) var auditWriteFailed = false
    var question = ""
    var reduceMotion = false
    /// 「帮我批准」模式下，审查 Agent 返回 allow 时是否直接执行（不弹确认）。
    /// 设为 false 则恢复为 allow 也需要用户点击批准。ask / deny / 审查失败的行为不受此开关影响。
    var autoRunReviewedAllow = true
    private(set) var excerpt: String?
    private(set) var sharesTerminalViewport = false
    private(set) var turns: [Turn] = []
    private(set) var mode: TerminalAssistantMode = .review
    var isWorking: Bool { pendingID != nil }
    var isAwaitingApproval: Bool { approval != nil }
    var isBusy: Bool { isWorking || isAwaitingApproval }
    private var job: Task<Void, Never>?
    private var pendingID: UUID?
    private var approval: Approval?
    private var providerRevision: UUID?
    private var investigation: Investigation?
    private var failedPlan: PlanRequest?
    private var activePlan: PlanRequest?

    func open() { isPresented = true }

    func close() {
        clearSharedViewport()
        isPresented = false
    }

    func clearSharedViewport() {
        excerpt = nil
        sharesTerminalViewport = false
    }

    func connectionEnded() {
        interrupt(.connectionEnded)
        clearSharedViewport()
    }

    func providerChanged() {
        interrupt(.serviceChanged)
        clearSharedViewport()
        providerRevision = nil
    }

    func bindHistory(_ scope: TerminalAssistantHistoryScope) {
        guard historyScope?.key != scope.key else { historyScope = scope; return }
        newConversation()
        historyScope = scope
        do {
            if let latest = try historyStore.list(scope: scope).first {
                restore(latest)
            }
        } catch { historyIssue = "无法读取终端助手的本地对话历史。" }
    }

    func newConversation() {
        interrupt(.conversationChanged)
        clearSharedViewport()
        turns.removeAll()
        question = ""
        conversationID = UUID()
        historyRevision = nil
        providerRevision = nil
        historyIssue = nil
    }

    func history() throws -> [Conversation] { try historyStore.list() }

    func canResume(_ conversation: Conversation) -> Bool { conversation.scope.key == historyScope?.key }

    func resume(_ conversation: Conversation) throws {
        guard canResume(conversation) else { return }
        if conversation.id != conversationID { newConversation() }
        else if isBusy { return }
        guard let latest = try historyStore.read(conversation.id, scope: conversation.scope) else {
            throw TerminalAssistantHistoryStore<Turn>.Failure.conflict
        }
        restore(latest)
    }

    func deleteConversation(_ conversation: Conversation) throws {
        let isActive = conversation.id == conversationID
        if isActive { interrupt(.conversationChanged) }
        try historyStore.delete(conversation.id, scope: conversation.scope)
        if isActive { newConversation() }
    }

    private func restore(_ conversation: Conversation) {
        conversationID = conversation.id
        historyRevision = conversation.revision
        turns = conversation.turns.map { $0.archived(isPending: false) }
        historyIssue = nil
    }

    private func persist() {
        guard let scope = historyScope, let title = turns.compactMap(\.question).first else { return }
        let document = Conversation(id: conversationID, revision: UUID(), scope: scope,
            title: String(title.prefix(120)), updatedAt: .now,
            turns: turns.map { $0.archived(isPending: $0.id == pendingID) })
        do {
            try historyStore.save(document, replacing: historyRevision)
            historyRevision = document.revision
            historyIssue = nil
        } catch TerminalAssistantHistoryStore<Turn>.Failure.conflict {
            historyIssue = "对话历史已在其他窗口更改。请从历史记录重新打开，或新建对话。"
        } catch TerminalAssistantHistoryStore<Turn>.Failure.tooLarge {
            historyIssue = "此对话超过本地存储上限。请新建对话以保存后续消息。"
        } catch {
            historyIssue = "无法保存终端助手的本地对话历史。"
        }
    }

    /// Do not reuse a conversation edited or deleted from another window.
    private func historyIsCurrent() -> Bool {
        guard let historyRevision, let historyScope else { return true }
        do {
            if try historyStore.read(conversationID, scope: historyScope)?.revision == historyRevision { return true }
            historyIssue = "对话历史已在其他窗口更改。请从历史记录重新打开，或新建对话。"
        } catch {
            historyIssue = "无法读取终端助手的本地对话历史。"
        }
        return false
    }

    func isWorkingOn(_ id: UUID) -> Bool { pendingID == id }

    func setApprovalMode(_ mode: TerminalAssistantMode) {
        guard !isBusy else { return }
        if self.mode != mode { failedPlan = nil }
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

    func stop() { interrupt(.user) }

    private func interrupt(_ reason: Interruption) {
        let current = pendingID ?? approval?.turn
        if let approval { recordChoice(approval, .cancelled) }
        failedPlan = reason == .user && current != nil && turns.last?.action == nil ? activePlan : nil
        activePlan = nil
        if reason != .user { investigation = nil }
        approval = nil
        pendingID = nil
        job?.cancel()
        job = nil
        if let current {
            mutate(current) {
                switch $0.actionState {
                case .result, .containers: break
                default: $0.interruption = reason; $0.actionState = nil
                }
                $0.retrying = false
            }
            persist()
        }
    }

    func send(platform: TerminalAIPlatform, transport: TerminalAssistantTransport, tools: TerminalAssistantTools?,
              visibleTerminal: String?, chinese: Bool, using store: AIServiceStore) {
        let originalQuestion = question
        let text = originalQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPresented, !isBusy, AIReviewedText.accepts(text), let target = store.generationTarget() else { return }
        prepareProvider(target)
        guard historyIsCurrent() else { return }
        let boundTools = tools.flatMap { $0.transport == transport ? $0 : nil }
        let history = Self.historyEntries(in: turns, audience: Self.audience(for: target))
        let reviewContext = history.flatMap { entry in
            [TerminalCommandReviewRequest.Entry(kind: "previousQuestion", text: entry.question)] + entry.steps.map { step in
                .init(kind: "previousStep", text: [step.answer, step.operation, step.observation, step.output]
                    .compactMap { $0 }.joined(separator: "\n"))
            }
        }
        let task = Investigation(question: text, transport: transport, platform: platform, tools: boundTools, target: target,
                                 language: chinese ? "Simplified Chinese" : "English", history: history,
                                 originalQuestion: originalQuestion, reviewContext: reviewContext)
        question = ""
        let terminal = excerpt ?? sharedViewport(visibleTerminal)
        excerpt = nil
        request(task, step: 1, terminal: terminal, evidence: nil, using: store)
    }

    private static func audience(for target: AIGenerationTarget) -> String {
        TerminalAssistantHistoryScope.fingerprint([target.profile.id.uuidString, target.profile.credentialScope ?? ""])
    }

    func canContinue(_ turn: Turn) -> Bool {
        guard isPresented, !isBusy, !turn.cancelled, turn.step <= Self.maxSteps,
              turns.last?.id == turn.id, let task = investigation, task.tools?.isAvailable() == true else { return false }
        switch turn.actionState {
        case .result, .containers, .failed, .executionFailed, .denied, .blocked, .auditUnavailable: return true
        default: return false
        }
    }

    func continueInvestigation(_ id: UUID, visibleTerminal: String?, using store: AIServiceStore) {
        guard let turn = turns.last, turn.id == id, canContinue(turn) else { return }
        if advance(turn, terminal: excerpt ?? sharedViewport(visibleTerminal), using: store) { excerpt = nil }
    }

    @discardableResult
    private func advance(_ turn: Turn, terminal: String?, using store: AIServiceStore, allowActions: Bool = true) -> Bool {
        guard isPresented, !isBusy, !turn.cancelled, turn.step <= Self.maxSteps, turns.last?.id == turn.id,
              var task = investigation, task.tools?.isAvailable() == true, let action = turn.action,
              store.permitsGeneration(task.target), historyIsCurrent() else { return false }
        guard let observation = Self.observation(for: turn) else { return false }
        task.attempted.insert(task.operationKey(action))
        let reference = Self.prefix(action.reference, bytes: 768)
        let evidence = Evidence(operation: reference, observation: observation, argv: action.command?.argv,
                                approvedOutput: turn.feedbackOutput, doNotRepeat: true)
        task.reviewContext.append(.init(kind: "priorOperation", text: action.reference + "\n" + observation
            + (turn.feedbackOutput.map { "\n" + $0 } ?? "")))
        request(task, step: turn.step + 1, terminal: terminal, evidence: evidence, using: store, allowActions: allowActions)
        return true
    }

    private func request(_ task: Investigation, step: Int, terminal: String?, evidence: Evidence?, using store: AIServiceStore,
                         allowActions: Bool = true) {
        let offered = allowActions && mode != .suggestions && step <= Self.maxSteps && task.tools?.isAvailable() == true
            ? task.tools?.offers ?? [] : []
        let terminalContext = TerminalContext(transport: task.transport.rawValue, platform: task.platform.modelContext)
        let payload = Payload(terminalContext: terminalContext, language: task.language, availableActions: offered,
                              conversation: task.history, question: task.question, approvedTerminalExcerpt: terminal,
                              earlierStepMetadata: task.metadata, approvedEvidence: evidence)
        let turn = Turn(id: UUID(), question: step == 1 ? task.question : nil, usedExcerpt: terminal != nil, step: step,
                        audience: Self.audience(for: task.target))
        turns.append(turn)
        runPlanner(.init(turn: turn.id, task: task, payload: payload), using: store)
        persist()
    }

    func canRetryAnalysis(_ turn: Turn) -> Bool {
        isPresented && !isBusy && (turn.failure != nil || turn.interruption == .user)
            && turns.last?.id == turn.id && failedPlan?.turn == turn.id
    }

    func retryAnalysis(_ id: UUID, using store: AIServiceStore) {
        guard let turn = turns.last, turn.id == id, canRetryAnalysis(turn), let plan = failedPlan,
              store.permitsGeneration(plan.task.target), plan.task.tools?.isAvailable() != false,
              historyIsCurrent() else { return }
        mutate(id) { $0.failure = nil; $0.interruption = nil; $0.answer = ""; $0.action = nil; $0.actionState = nil; $0.drafts = [] }
        runPlanner(plan, using: store)
        persist()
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
        activePlan = plan
        pendingID = plan.turn
        job = Task { [weak self] in
            guard let self else { return }
            let id = plan.turn
            do {
                let reply = try await self.planReply(plan, using: store)
                let action = reply.action
                self.mutate(id) { $0.retrying = false }
                try await self.reveal(reply.answer, id: id)
                try Task.checkCancellation()
                guard self.pendingID == id, store.permitsGeneration(task.target) else { throw CancellationError() }
                self.mutate(id) { $0.drafts = reply.drafts; $0.action = action }
                guard let action, let tools = task.tools else { self.finish(id) { _ in }; return }
                var review: TerminalCommandReview?
                var reviewError: AIServiceError?
                if let command = action.command {
                    let context = tools.auditContext(platform: task.platform)
                    var proposed = TerminalCommandAuditEvent(id: id, kind: .proposed)
                    proposed.context = context
                    proposed.mode = self.mode.rawValue
                    proposed.argv = command.argv
                    proposed.command = command.display
                    proposed.purpose = command.purpose
                    proposed.channelState = tools.isAvailable() ? .available : .unavailable
                    guard await self.record(proposed) else {
                        self.finish(id) { $0.actionState = .auditUnavailable }
                        return
                    }
                    if self.mode == .review {
                        self.mutate(id) { $0.actionState = .reviewing }
                        let result = await self.review(command, id: id, context: context, for: task, using: store)
                        if result.auditUnavailable {
                            self.finish(id) { $0.actionState = .auditUnavailable }
                            return
                        }
                        if result.cancelled {
                            self.finish(id) { $0.actionState = .unavailable }
                            return
                        }
                        review = result.verdict
                        reviewError = result.error
                    } else {
                        var decision = TerminalCommandAuditEvent(id: id, kind: .decision)
                        decision.decision = .ask
                        decision.decisionSource = .manualMode
                        decision.channelState = tools.isAvailable() ? .available : .unavailable
                        guard await self.record(decision) else {
                            self.finish(id) { $0.actionState = .auditUnavailable }
                            return
                        }
                    }
                }
                try Task.checkCancellation()
                guard self.pendingID == id, store.permitsGeneration(task.target), tools.isAvailable() else {
                    self.finish(id) { $0.actionState = .unavailable }
                    return
                }
                if review?.decision == .deny {
                    self.finish(id) { $0.review = review; $0.actionState = .blocked }
                    if let turn = self.turns.last, turn.id == id {
                        self.advance(turn, terminal: nil, using: store, allowActions: false)
                    }
                    return
                }
                let requirement: ApprovalRequirement = if reviewError != nil { .reviewFallback }
                else if review?.decision == .ask { .reviewAsk }
                else if review?.decision == .allow { .reviewAllow }
                else { .manualMode }

                let pending = Approval(turn: id, action: action, tools: tools, target: task.target)
                // 仅当：帮我批准模式 + 审查 Agent 明确返回 allow + 开关开启，才跳过人工确认。
                // ask、审查失败降级（reviewFallback）、手动模式一律仍然弹窗。
                let autoRun = self.mode == .review && self.autoRunReviewedAllow && requirement == .reviewAllow

                self.finish(id) {
                    $0.review = review
                    $0.reviewError = reviewError
                    $0.approvalRequirement = requirement
                    $0.autoExecuted = autoRun ? true : nil
                    $0.actionState = autoRun ? .running : .awaitingApproval
                }
                if autoRun {
                    // finish 已释放 pendingID，execute 内部的 !isWorking 守卫才能通过；顺序不可调换。
                    self.execute(pending, auto: true, using: store)
                } else {
                    self.approval = pending
                }
            } catch is CancellationError {
                self.finish(id) {
                    $0.retrying = false
                    $0.interruption = !store.permitsGeneration(task.target) ? .serviceChanged
                        : task.tools?.isAvailable() == false ? .connectionEnded : .interrupted
                    $0.actionState = nil
                }
            } catch {
                guard self.pendingID == id, store.permitsGeneration(task.target), task.tools?.isAvailable() != false else {
                    self.finish(id) {
                        $0.retrying = false
                        $0.interruption = store.permitsGeneration(task.target) ? .connectionEnded : .serviceChanged
                    }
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
        for group in compact.conversation.indices where input.utf8.count > AITextDraftClient.maxTerminalInputBytes {
            for step in compact.conversation[group].steps.indices where input.utf8.count > AITextDraftClient.maxTerminalInputBytes {
                guard compact.conversation[group].steps[step].output != nil else { continue }
                compact.conversation[group].steps[step].output = nil
                compact.conversation[group].steps[step].outputExcerpted = true
                input = try encode(compact)
            }
        }
        while input.utf8.count > AITextDraftClient.maxTerminalInputBytes && !compact.conversation.isEmpty {
            compact.conversation.removeFirst()
            input = try encode(compact)
        }
        return input
    }

    private struct ReviewOutcome {
        var verdict: TerminalCommandReview?
        var error: AIServiceError?
        var auditUnavailable = false
        var cancelled = false
    }

    private func review(_ command: TerminalAssistantCommand, id: UUID, context: TerminalCommandAuditContext,
                        for task: Investigation, using store: AIServiceStore) async -> ReviewOutcome {
        var event = TerminalCommandAuditEvent(id: id, kind: .decision)
        var verdict: TerminalCommandReview?
        var reviewError: AIServiceError?
        var cancelled = false
        do {
            try Task.checkCancellation()
            guard task.tools?.isAvailable() == true, store.permitsGeneration(task.target) else { throw CancellationError() }
            let prompt = try TerminalCommandReviewPrompt.load()
            let request = TerminalCommandReviewRequest(context: context, mode: mode.rawValue,
                language: task.language, command: command, completeCommand: command.display,
                task: task.originalQuestion, recentContext: task.reviewContext)
            let input = try request.encoded(limit: AITextDraftClient.maxTerminalInputBytes)
            var started = TerminalCommandAuditEvent(id: id, kind: .reviewRequest)
            started.reviewInput = input
            started.promptVersion = prompt.version
            started.promptSHA256 = prompt.sha256
            started.model = task.target.profile.model
            guard await record(started) else { return .init(auditUnavailable: true) }
            let raw = try await store.generate(task.target, instructions: prompt.instructions, reviewedText: input,
                                               structuredJSON: true, outputBudget: .commandReview)
            event.rawReviewOutput = raw
            let parsed = try TerminalCommandReview.parse(raw)
            verdict = parsed
            event.decision = parsed.decision
            event.decisionSource = .reviewer
            event.reason = parsed.reason
            event.risk = parsed.risk.rawValue
            if parsed.decision == .deny { event.userChoice = .notRequired }
        } catch is CancellationError {
            cancelled = true
            event.userChoice = .cancelled
        } catch {
            let failure = error as? AIServiceError ?? .network
            reviewError = failure
            event.decision = .ask
            event.decisionSource = .reviewFallback
            event.fallbackReason = Self.reviewFailure(failure)
        }
        event.channelState = task.tools?.isAvailable() == true ? .available : .unavailable
        // Record when review completes, not when the request began.
        event.timestamp = .now
        guard await record(event) else { return .init(auditUnavailable: true) }
        return .init(verdict: verdict, error: reviewError, cancelled: cancelled)
    }

    private static func reviewFailure(_ failure: AIServiceError) -> String {
        switch failure {
        case .timedOut: "timeout"
        case .network, .redirect: "transport_failure"
        case .malformed, .generationEmpty, .generationTruncated: "invalid_response: \(failure)"
        default: "review_unavailable: \(failure)"
        }
    }

    @discardableResult
    private func record(_ event: TerminalCommandAuditEvent) async -> Bool {
        do { try await auditStore.append(event); return true }
        catch { auditWriteFailed = true; return false }
    }

    private func recordChoice(_ approval: Approval, _ choice: TerminalCommandAuditEvent.UserChoice) {
        guard approval.action.command != nil else { return }
        var event = TerminalCommandAuditEvent(id: approval.turn, kind: .userChoice)
        event.userChoice = choice
        event.channelState = approval.tools.isAvailable() ? .available : .unavailable
        Task { await record(event) }
    }

    func deny(_ id: UUID) {
        guard let approval, approval.turn == id else { return }
        recordChoice(approval, .declined)
        self.approval = nil
        mutate(id) { $0.actionState = .denied }
        persist()
    }

    func approve(_ id: UUID, using store: AIServiceStore) {
        guard let approval, approval.turn == id, isPresented, !isWorking, mode != .suggestions else { return }
        self.approval = nil
        execute(approval, auto: false, using: store)
    }

    /// 两种调用来源：
    /// 1. 用户明确批准当前待确认的动作（auto == false，审计记为 .approved）
    /// 2. 审查 Agent 返回 allow 且自动执行开关开启（auto == true，审计记为 .notRequired，与用户批准区分）
    private func execute(_ approval: Approval, auto: Bool, using store: AIServiceStore) {
        let id = approval.turn
        let choice: TerminalCommandAuditEvent.UserChoice = auto ? .notRequired : .approved
        guard isPresented, !isWorking, turns.last?.id == id, mode != .suggestions else {
            // 自动路径下卡片已经显示为 running，守卫失败时必须收尾，避免状态卡死。
            if auto {
                mutate(id) { $0.actionState = .unavailable }
                persist()
            }
            return
        }
        guard store.permitsGeneration(approval.target), approval.tools.isAvailable() else {
            recordChoice(approval, choice)
            mutate(id) { $0.actionState = .unavailable }
            persist()
            return
        }
        pendingID = id
        mutate(id) { $0.actionState = .running }
        job = Task { [weak self] in
            guard let self else { return }
            let audited = approval.action.command != nil
            var started: ContinuousClock.Instant?
            do {
                if audited {
                    var selected = TerminalCommandAuditEvent(id: id, kind: .userChoice)
                    selected.userChoice = choice
                    selected.channelState = approval.tools.isAvailable() ? .available : .unavailable
                    guard await self.record(selected) else {
                        self.finish(id) { $0.actionState = .auditUnavailable }
                        return
                    }
                    try Task.checkCancellation()
                    var dispatch = TerminalCommandAuditEvent(id: id, kind: .executionIntent)
                    dispatch.channelState = approval.tools.isAvailable() ? .available : .unavailable
                    guard await self.record(dispatch) else {
                        self.finish(id) { $0.actionState = .auditUnavailable }
                        return
                    }
                }
                try Task.checkCancellation()
                guard store.permitsGeneration(approval.target), approval.tools.isAvailable() else { throw CancellationError() }
                started = .now
                let output: ActionState
                switch approval.action {
                case .listRunningContainers:
                    guard let list = approval.tools.listRunningContainers else { throw CancellationError() }
                    output = .containers(try await list())
                case .command(let command):
                    output = .result(try await approval.tools.runCommand(command, auto ? .standard : .userApproved))
                }
                if self.pendingID == id {
                    self.mutate(id) { $0.actionState = output }
                    self.persist()
                }
                var recorded = true
                if case .result(let result) = output {
                    var completed = Self.executionEvent(id, start: started, state: .exited)
                    completed.exitCode = result.exitStatus
                    completed.stdout = result.stdoutBytes
                    completed.stderr = result.stderrBytes
                    completed.outputEncoding = "base64"
                    if result.stdoutLimited { completed.stdoutOmission = "已省略：stdout 超出捕获上限；未保留部分的字节数未知" }
                    if result.stderrLimited { completed.stderrOmission = "已省略：stderr 超出捕获上限；未保留部分的字节数未知" }
                    recorded = await self.record(completed)
                }
                guard !Task.isCancelled, store.permitsGeneration(approval.target), self.pendingID == id else { return }
                self.finish(id) { $0.actionState = output }
                if recorded, case .result = output, let turn = self.turns.last, turn.id == id {
                    // This exact command's approval covered its bounded result, not a new viewport capture.
                    self.advance(turn, terminal: nil, using: store)
                }
            } catch {
                let cancelled = error is CancellationError
                if audited {
                    let available = approval.tools.isAvailable()
                    var outcome = Self.executionEvent(id, start: started, state: !available ? .unavailable : cancelled ? .cancelled : .failed)
                    outcome.executionError = if started == nil { "not_dispatched" }
                    else if cancelled { "cancelled_after_dispatch; exit status unknown" }
                    else if let ssh = error as? WorkspaceModel.ToolFailure {
                        "ssh_tool_failure: admission=\(String(describing: ssh.admissionStatus)); result=\(String(describing: ssh.resultStatus))"
                    } else if let local = error as? TerminalAssistantLocalProcess.Failure {
                        "local_process_failure: \(local)"
                    } else { String(describing: type(of: error)) }
                    if started != nil {
                        outcome.stdoutOmission = "已省略：未收到可用的 stdout"
                        outcome.stderrOmission = "已省略：未收到可用的 stderr"
                    }
                    await self.record(outcome)
                }
                self.finish(id) {
                    if cancelled { $0.actionState = .unavailable }
                    else if audited { $0.actionState = .executionFailed(.init(error)) }
                    else { $0.actionState = .failed }
                }
            }
        }
    }

    private static func executionEvent(_ id: UUID, start: ContinuousClock.Instant?,
                                       state: TerminalCommandAuditEvent.ChannelState) -> TerminalCommandAuditEvent {
        var event = TerminalCommandAuditEvent(id: id, kind: .executionFinished)
        event.channelState = state
        if let start {
            let elapsed = start.duration(to: .now).components
            event.elapsedMilliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        }
        return event
    }

    private func prepareProvider(_ target: AIGenerationTarget) {
        if let providerRevision, providerRevision != target.revision { providerChanged() }
        providerRevision = target.revision
    }

    private func sharedViewport(_ text: String?) -> String? {
        guard sharesTerminalViewport, let text, AIReviewedText.accepts(text) else { return nil }
        return text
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
        activePlan = nil
        persist()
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
