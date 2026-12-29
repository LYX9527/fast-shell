import type {
  AgentExecOutput,
  ConnectionProfile,
  DockerContainerPage,
  DockerContainerStatItem,
  ForwardRuleInfo,
  RemoteListeningPortItem,
  RemoteProcessItem,
  RemoteTextSnapshot,
  ServerMetricsSnapshot,
  SftpDirListing,
  SftpEntry,
  SshVaultKeyItem,
  TerminalEventPayload,
} from "../types";
import { callBackend, onBackendEvent, utf8ToBase64 } from "./transport";

export function createTerminalSshBackendCommands() {
  return {
    // Terminal / SSH / SFTP
    onTerminalEvent: (cb: (ev: TerminalEventPayload) => void) =>
      onBackendEvent<TerminalEventPayload>("terminal://event", cb),
    openLocalTerminal: (rows: number, cols: number, shell?: string) =>
      callBackend<number>("term_open_local", {
        rows,
        cols,
        shell: shell || null,
      }),
    openSshTerminal: (profileId: string, rows: number, cols: number) =>
      callBackend<number>("term_open_ssh", { profileId, rows, cols }),
    openTelnetTerminal: (
      profile: ConnectionProfile,
      rows: number,
      cols: number
    ) =>
      callBackend<number>("term_open_telnet", {
        profile,
        profileId: profile.id,
        cols,
        rows,
      }),
    openSerialTerminal: (
      profile: ConnectionProfile,
      rows: number,
      cols: number
    ) =>
      callBackend<number>("term_open_serial", {
        profile,
        profileId: profile.id,
        cols,
        rows,
      }),
    listSerialPorts: () => callBackend<string[]>("term_list_serial_ports"),
    openMoshTerminal: (
      profile: ConnectionProfile,
      rows: number,
      cols: number
    ) =>
      callBackend<number>("term_open_mosh", {
        profile,
        profileId: profile.id,
        cols,
        rows,
      }),
    replySshChallenge: (params: {
      sessionId: number;
      challengeId: number;
      hop: number;
      prompt: string;
      secret?: string;
      keyPath?: string;
      passphrase?: string;
      responses?: string[];
      rememberHost: boolean;
      fingerprint?: string;
    }) => callBackend<void>("term_reply_challenge", params),
    writeTerminal: (sessionId: number, text: string) =>
      callBackend<void>("term_write", {
        sessionId,
        dataBase64: utf8ToBase64(text),
      }),
    broadcastTerminal: (sessionIds: number[], text: string) =>
      callBackend<number>("term_broadcast_write", {
        sessionIds,
        dataBase64: utf8ToBase64(text),
      }),
    resizeTerminal: (sessionId: number, rows: number, cols: number) =>
      callBackend<void>("term_resize", { sessionId, rows, cols }),
    closeTerminal: (sessionId: number) =>
      callBackend<void>("term_close", { sessionId }),
    startRecording: (sessionId: number, rows: number, cols: number) =>
      callBackend<void>("term_start_recording", { sessionId, rows, cols }),
    stopRecording: (sessionId: number) =>
      callBackend<string>("term_stop_recording", { sessionId }),

    startForward: (
      sessionId: number,
      kind: "local" | "dynamic" | "remote",
      localPort: number,
      targetHost: string,
      targetPort: number,
      ipv6 = false
    ) =>
      callBackend<ForwardRuleInfo>("ssh_start_forward", {
        sessionId,
        kind,
        localPort,
        targetHost,
        targetPort,
        ipv6,
      }),
    stopForward: (sessionId: number, forwardId: number) =>
      callBackend<void>("ssh_stop_forward", { sessionId, forwardId }),
    listForwards: (sessionId: number) =>
      callBackend<ForwardRuleInfo[]>("ssh_list_forwards", { sessionId }),
    probeMetrics: (sessionId: number) =>
      callBackend<ServerMetricsSnapshot>("ssh_probe_metrics", { sessionId }),
    probeFacts: (sessionId: number) =>
      callBackend<{ fields: Record<string, string> }>("ssh_probe_facts", {
        sessionId,
      }),
    sshKeyVaultList: () =>
      callBackend<SshVaultKeyItem[]>("ssh_key_vault_list"),
    sshKeyVaultGenerate: (params: {
      name: string;
      algorithm: "ed25519" | "rsa" | string;
      passphrase?: string | null;
    }) =>
      callBackend<SshVaultKeyItem>("ssh_key_vault_generate", {
        name: params.name,
        algorithm: params.algorithm,
        passphrase: params.passphrase ?? null,
      }),
    sshKeyVaultImport: (params: {
      name: string;
      contentOrPath: string;
      passphrase?: string | null;
    }) =>
      callBackend<SshVaultKeyItem>("ssh_key_vault_import", {
        name: params.name,
        contentOrPath: params.contentOrPath,
        passphrase: params.passphrase ?? null,
      }),
    sshKeyVaultDelete: (id: string) =>
      callBackend<void>("ssh_key_vault_delete", { id }),
    sshDeployPublicKey: (params: {
      sessionId?: number | null;
      profileId?: string | null;
      publicKey: string;
    }) =>
      callBackend<string>("ssh_deploy_public_key", {
        sessionId: params.sessionId ?? null,
        profileId: params.profileId ?? null,
        publicKey: params.publicKey,
      }),
    sshServerProcesses: (sessionId: number, sortBy: "cpu" | "mem" = "cpu") =>
      callBackend<RemoteProcessItem[]>("ssh_server_processes", {
        sessionId,
        sortBy,
      }),
    sshServerPorts: (sessionId: number) =>
      callBackend<RemoteListeningPortItem[]>("ssh_server_ports", { sessionId }),
    sshServerKill: (sessionId: number, pid: number, signal = "TERM") =>
      callBackend<void>("ssh_server_kill", { sessionId, pid, signal }),

    listLocalDir: (path?: string) =>
      callBackend<SftpDirListing>("local_fs_list_dir", { path: path || null }),
    statLocalPaths: (paths: string[]) =>
      callBackend<SftpEntry[]>("local_fs_stat_paths", { paths }),
    sftpListDir: (sessionId: number, path: string, cursor?: string | null) =>
      callBackend<SftpDirListing>("sftp_list_dir", {
        sessionId,
        path,
        cursor: cursor ?? null,
      }),
    sftpCancelActive: (sessionId: number) =>
      callBackend<number>("sftp_cancel_active", { sessionId }),
    sftpRemoteCopy: (
      sessionId: number,
      sourcePath: string,
      destPath: string
    ) =>
      callBackend<void>("sftp_remote_copy", {
        sessionId,
        sourcePath,
        destPath,
      }),
    sftpUploadDir: (
      sessionId: number,
      localDir: string,
      remoteParentDir: string
    ) =>
      callBackend<number>("sftp_upload_dir", {
        sessionId,
        localDir,
        remoteParentDir,
      }),
    sftpDownloadDir: (
      sessionId: number,
      remoteDir: string,
      localParentDir: string
    ) =>
      callBackend<number>("sftp_download_dir", {
        sessionId,
        remoteDir,
        localParentDir,
      }),
    sftpReadText: (sessionId: number, remotePath: string) =>
      callBackend<RemoteTextSnapshot>("sftp_read_text", {
        sessionId,
        remotePath,
      }),
    sftpSaveText: (
      sessionId: number,
      remotePath: string,
      expectedDigest: string,
      content: string,
      encoding?: string,
      lineEnding?: string
    ) =>
      callBackend<string>("sftp_save_text", {
        sessionId,
        remotePath,
        expectedDigest,
        content,
        encoding: encoding ?? null,
        lineEnding: lineEnding ?? null,
      }),
    sftpMkdir: (sessionId: number, remotePath: string) =>
      callBackend<void>("sftp_mkdir", { sessionId, remotePath }),
    sftpRename: (sessionId: number, fromPath: string, toPath: string) =>
      callBackend<void>("sftp_rename", { sessionId, fromPath, toPath }),
    sftpDelete: (sessionId: number, remotePath: string) =>
      callBackend<void>("sftp_delete", { sessionId, remotePath }),
    sftpChmod: (sessionId: number, remotePath: string, modeOctal: string) =>
      callBackend<void>("sftp_chmod", { sessionId, remotePath, modeOctal }),
    sftpDownload: (sessionId: number, remotePath: string, localPath: string) =>
      callBackend<void>("sftp_download", { sessionId, remotePath, localPath }),
    sftpUpload: (
      sessionId: number,
      localPath: string,
      remotePath: string,
      overwrite?: boolean
    ) =>
      callBackend<void>("sftp_upload", {
        sessionId,
        localPath,
        remotePath,
        overwrite: overwrite ?? null,
      }),

    // SSH Docker Inspector, Logs & Exec + Isolated Agent Exec
    dockerProbe: (sessionId: number) =>
      callBackend<string | null>("ssh_docker_probe", { sessionId }),
    dockerList: (sessionId: number, socket: string, offset = 0) =>
      callBackend<DockerContainerPage>("ssh_docker_list", {
        sessionId,
        socket,
        offset,
      }),
    dockerInspect: (sessionId: number, socket: string, containerId: string) =>
      callBackend<Record<string, unknown>>("ssh_docker_inspect", {
        sessionId,
        socket,
        containerId,
      }),
    dockerAction: (
      sessionId: number,
      socket: string,
      containerId: string,
      action: "start" | "stop" | "restart"
    ) =>
      callBackend<string>("ssh_docker_action", {
        sessionId,
        socket,
        containerId,
        action,
      }),
    dockerStats: (sessionId: number, socket: string) =>
      callBackend<Record<string, DockerContainerStatItem>>("ssh_docker_stats", {
        sessionId,
        socket,
      }),
    dockerOpenStream: (
      sessionId: number,
      containerId: string,
      socket: string,
      interactive: boolean,
      rows: number,
      cols: number
    ) =>
      callBackend<number>("ssh_docker_open_stream", {
        sessionId,
        containerId,
        socket,
        interactive,
        rows,
        cols,
      }),
    sshAgentExec: (sessionId: number, argv: string[]) =>
      callBackend<AgentExecOutput>("ssh_agent_exec", { sessionId, argv }),
    localAgentExec: (argv: string[]) =>
      callBackend<AgentExecOutput>("local_agent_exec", { argv }),
  };
}
