import FastShellCore
import Foundation

/// A failed auxiliary invocation is distinct from a command that returned a nonzero exit code.
enum TerminalAssistantExecutionFailure: String, Codable {
    case timedOut, outputLimit, localLaunch, sshRejected, sshBusy, sshUnavailable, invalidResponse, noResult

    init(_ error: Error) {
        if let local = error as? TerminalAssistantLocalProcess.Failure {
            self = switch local {
            case .deadline: .timedOut
            case .outputLimit: .outputLimit
            case .launch: .localLaunch
            case .interrupted: .noResult
            }
        } else if let ssh = error as? WorkspaceModel.ToolFailure {
            // See FS_SSH_AGENT_EXEC results in fastshell_core.h; admission is a separate status space.
            self = switch ssh.resultStatus {
            case 2: .timedOut
            case 3: .sshRejected
            case 5: .invalidResponse
            case 8: .outputLimit
            default:
                switch ssh.admissionStatus {
                case FS_BUSY, FS_LIMIT: .sshBusy
                case FS_CLOSED, FS_NOT_FOUND, FS_UNAVAILABLE: .sshUnavailable
                default: .noResult
                }
            }
        } else if let serviceError = error as? AIServiceError, case .malformed = serviceError {
            self = .invalidResponse
        } else {
            self = .noResult
        }
    }

    var label: LocalizedStringResource {
        switch self {
        case .timedOut: "等待命令结果超时，未能确认命令是否结束。没有自动重试。"
        case .outputLimit: "命令输出超过了执行上限。"
        case .localLaunch: "无法启动本地命令。"
        case .sshRejected: "SSH 服务器拒绝了命令请求。"
        case .sshBusy: "SSH 命令执行通道正忙，未启动命令。"
        case .sshUnavailable: "SSH 命令执行通道不可用，未启动命令。"
        case .invalidResponse: "收到了无效的命令结果。"
        case .noResult: "未收到可验证的执行结果。"
        }
    }
}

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

enum TerminalAssistantMode: String {
    case suggestions, ask, review

    var title: LocalizedStringResource {
        switch self {
        case .suggestions: "仅建议"
        case .ask: "请求批准"
        case .review: "帮我批准"
        }
    }

    var icon: String {
        switch self {
        case .suggestions: "text.bubble"
        case .ask: "hand.raised"
        case .review: "checkmark.shield"
        }
    }
}

/// Persisted turns and the context derived from them for subsequent questions.
extension TerminalAssistantSession {
    enum ActionState: Codable {
        case reviewing, awaitingApproval, running, denied, unavailable, failed, blocked
        case auditUnavailable
        case executionFailed(TerminalAssistantExecutionFailure)
        case containers(TerminalAssistantTools.RunningContainers)
        case result(TerminalCommandResult)
    }

    enum ApprovalRequirement: Codable, Equatable {
        case reviewAllow, reviewAsk, manualMode, reviewFallback
    }

    enum Interruption: Codable, Equatable {
        case user, connectionEnded, serviceChanged, conversationChanged, interrupted

        var label: LocalizedStringResource {
            switch self {
            case .user: "已取消此步。之前的结果仍可用于继续分析。"
            case .connectionEnded: "连接已结束，此步未完成。已有结果已保留。"
            case .serviceChanged: "AI 服务已更改，此步未完成。已有对话已保留。"
            case .conversationChanged: "已切换对话，此步未完成。"
            case .interrupted: "此步已中断。可根据已有结果继续分析。"
            }
        }
    }

    struct Turn: Codable, Identifiable {
        let id: UUID
        let question: String?
        let usedExcerpt: Bool
        let step: Int
        let audience: String
        var interruption: Interruption?
        var answer = ""
        var drafts: [String] = []
        var action: TerminalAssistantAction?
        var actionState: ActionState?
        var review: TerminalCommandReview?
        var approvalRequirement: ApprovalRequirement?
        var reviewError: AIServiceError?
        var failure: AIServiceError?
        /// 审查 Agent 返回 allow 后未经人工确认直接执行（供 UI 标注）。
        /// 刻意用 Optional：Turn 是 Codable，旧的历史记录里没有这个键，非可选属性会导致旧历史解码失败。
        var autoExecuted: Bool?
        var retrying = false
        var cancelled: Bool { interruption != nil }

        /// Pending permissions and in-flight work are never restored from the disk transcript.
        func archived(isPending: Bool) -> Self {
            var snapshot = self
            snapshot.retrying = false
            switch actionState {
            case .reviewing, .awaitingApproval, .running:
                snapshot.interruption = .interrupted
                snapshot.actionState = nil
            case nil where isPending:
                snapshot.interruption = .interrupted
            default: break
            }
            return snapshot
        }

        var searchableText: [String] {
            [question ?? "", answer, action?.reference ?? "", feedbackOutput ?? ""] + drafts
        }

        /// Send all captured text for the latest authorized result. The executor marks incomplete captures.
        var feedbackOutput: String? {
            guard case let .result(result) = actionState, !result.stdout.isEmpty || !result.stderr.isEmpty else { return nil }
            return [result.stdout.isEmpty ? nil : "stdout:\n\(result.stdout)", result.stderr.isEmpty ? nil : "stderr:\n\(result.stderr)"]
                .compactMap { $0 }.joined(separator: "\n\n")
        }
    }

    struct HistoryStep: Encodable {
        let answer: String
        let operation: String?
        let observation: String?
        var output: String?
        var outputExcerpted: Bool?
    }

    struct HistoryEntry: Encodable {
        let question: String
        var steps: [HistoryStep] = []
    }

    static func historyEntries(in turns: [Turn], audience: String) -> [HistoryEntry] {
        var groups: [[Turn]] = []
        for turn in turns {
            if turn.question != nil { groups.append([turn]) }
            else if !groups.isEmpty { groups[groups.count - 1].append(turn) }
        }
        return groups.compactMap { group -> HistoryEntry? in
            guard let first = group.first, first.audience == audience, let question = first.question else { return nil }
            // Never automatically resend material derived from an attached terminal viewport.
            guard !group.contains(where: \.usedExcerpt) else { return HistoryEntry(question: question) }
            let steps = group.compactMap { turn -> HistoryStep? in
                let observation = Self.observation(for: turn)
                let answer = turn.cancelled ? "" : turn.answer
                guard !answer.isEmpty || observation != nil else { return nil }
                return .init(answer: answer, operation: turn.action?.reference, observation: observation,
                             output: turn.feedbackOutput)
            }
            return .init(question: question, steps: steps)
        }.suffix(6).map { $0 }
    }

    static func observation(for turn: Turn) -> String? {
        if turn.cancelled { return "step interrupted; no confirmed result" }
        switch turn.actionState {
        case .result(let result):
            return "exit_status: \(result.exitStatus); stdout_limited: \(result.stdoutLimited); stderr_limited: \(result.stderrLimited)"
        case .containers(let result):
            return "running_container_count_observed: \(result.rows.count); limited: \(result.limited)"
        case .failed: return "auxiliary operation failed without usable output or a confirmed exit status"
        case .executionFailed(let failure): return "command execution failed (\(failure.rawValue)); no verified result"
        case .denied: return "user denied the operation; do not repeat it or route around the denial"
        case .blocked: return "independent review denied the operation: \(turn.review?.reason ?? "No reason available"); do not route around this denial"
        case .auditUnavailable: return "the command was not dispatched because the audit record could not be written"
        case .unavailable: return "connection or service became unavailable; no verified result"
        case .reviewing, .awaitingApproval: return "proposed only; not executed"
        case .running: return "execution is still pending; no verified result"
        case nil: return nil
        }
    }
}
