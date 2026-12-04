import Foundation

@MainActor
final class SessionPanelCache {
    private var samplers: [UInt64: ResourceSampler] = [:]
    private var browsers: [UInt64: RemoteFilesSession] = [:]
    private var dockerSessions: [UInt64: DockerInspectorSession] = [:]

    func docker(for session: UInt64) -> DockerInspectorSession {
        if let existing = dockerSessions[session] { return existing }
        let docker = DockerInspectorSession()
        dockerSessions[session] = docker
        return docker
    }

    func sampler(for session: UInt64) -> ResourceSampler {
        if let existing = samplers[session] { return existing }
        let sampler = ResourceSampler()
        samplers[session] = sampler
        return sampler
    }

    func files(for session: UInt64) -> RemoteFilesSession {
        if let existing = browsers[session] { return existing }
        let browser = RemoteFilesSession()
        browsers[session] = browser
        return browser
    }

    func retain(_ sessions: [UInt64]) {
        let remaining = Set(sessions)
        for key in samplers.keys.filter({ !remaining.contains($0) }) { samplers.removeValue(forKey: key)?.stop() }
        for key in browsers.keys.filter({ !remaining.contains($0) }) { browsers.removeValue(forKey: key)?.stop() }
        for key in dockerSessions.keys.filter({ !remaining.contains($0) }) { dockerSessions.removeValue(forKey: key)?.stop() }
    }
}
