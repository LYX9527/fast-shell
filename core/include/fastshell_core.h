#ifndef FASTSHELL_CORE_H
#define FASTSHELL_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct FsEngine FS_Engine;
typedef struct FsBatch FS_Batch;

typedef struct {
    uint16_t rows, cols, pixel_width, pixel_height;
} FS_Size;

typedef struct {
    uint64_t session;
    int32_t kind;
    int32_t value;
    int32_t signal;
    int32_t hop;
    const uint8_t *bytes;
    size_t length;
} FS_Event;

typedef struct {
    uint32_t connections;
    int32_t last_error;
    int32_t stopping;
} FS_ForwardStatus;

#define FS_ABI_VERSION 8
#define FS_OK 0
#define FS_TIMEOUT 1
#define FS_INVALID 2
#define FS_CLOSED 3
#define FS_NOT_FOUND 4
#define FS_LIMIT 5
#define FS_WOULD_BLOCK 6
#define FS_BUSY 7
#define FS_SYSTEM 8
#define FS_INTERNAL 9
#define FS_UNAVAILABLE 10
#define FS_KEY_INVALID 11
#define FS_KEY_UNSUPPORTED 12
#define FS_KEY_PASSPHRASE_REQUIRED 13
#define FS_KEY_DECRYPT_FAILED 14

#define FS_SSH_MAX_PRIVATE_KEY_BYTES 65536
#define FS_SSH_MAX_KEY_PASSPHRASE_BYTES 4096
#define FS_SSH_MAX_AUTH_PAYLOAD_BYTES 8192
#define FS_SSH_MAX_AGENT_PATH_BYTES 4096

#define FS_EVENT_STARTED 1
#define FS_EVENT_OUTPUT 2
#define FS_EVENT_INPUT_READY 3
#define FS_EVENT_EXITED 4
#define FS_EVENT_CANCELLED 5
#define FS_EVENT_FAILED 6
#define FS_EVENT_SSH_CHALLENGE 7
#define FS_EVENT_SSH_TOOL_RESULT 8
#define FS_EVENT_SSH_TOOL_PROGRESS 9
#define FS_SSH_HOST_KEY 1
#define FS_SSH_PASSWORD 2
#define FS_SSH_PRIVATE_KEY 3
#define FS_SSH_KEYBOARD_INTERACTIVE 4
#define FS_SSH_AGENT 5

#define FS_FAILURE_START 1
#define FS_FAILURE_READ 2
#define FS_FAILURE_WRITE 3
#define FS_FAILURE_RESIZE 4
#define FS_FAILURE_STALLED 5
#define FS_FAILURE_DRAIN 6
#define FS_FAILURE_INTERNAL 7
#define FS_FAILURE_SSH_CONNECT 8
#define FS_FAILURE_SSH_HOST_REJECTED 9
#define FS_FAILURE_SSH_PROMPT_EXPIRED 10
#define FS_FAILURE_SSH_AUTH_REJECTED 11
#define FS_FAILURE_SSH_SHELL_REJECTED 12
#define FS_FAILURE_SSH_LOST 13
#define FS_FAILURE_SSH_HOST_CHANGED 14
#define FS_FAILURE_SSH_ALGORITHM 15
#define FS_FAILURE_SSH_KEY_INVALID 16
#define FS_FAILURE_SSH_KEY_UNSUPPORTED 17
#define FS_FAILURE_SSH_KEY_PASSPHRASE_REQUIRED 18
#define FS_FAILURE_SSH_KEY_DECRYPT_FAILED 19
#define FS_FAILURE_SSH_AGENT_UNAVAILABLE 20
#define FS_FAILURE_MOSH_BOOTSTRAP 21
#define FS_FAILURE_MOSH_CLIENT 22

uint32_t fs_abi_version(void);
int32_t fs_engine_create(uint32_t expected_version, FS_Engine **out);
int32_t fs_open_local(FS_Engine *engine, FS_Size size, uint64_t *session);
/* Like fs_open_local, but uses an executable absolute path listed in /etc/shells.
   UTF-8 bytes are copied; arguments and shell expressions are not accepted. */
int32_t fs_open_local_with_shell(FS_Engine *engine, FS_Size size, const uint8_t *shell,
                                 size_t shell_len, uint64_t *session);
#define FS_EXTERNAL_TELNET 1
#define FS_EXTERNAL_SERIAL 2
#define FS_EXTERNAL_MOSH 3
/* Opens a local PTY with a user-selected absolute executable (no shell command or custom flags).
   UTF-8 fields are copied. Telnet takes host + TCP port; serial takes /dev/cu.* + baud rate;
   Mosh takes host + user and number=0. user_len must be zero for Telnet and serial. */
int32_t fs_open_external(FS_Engine *engine, FS_Size size, int32_t kind,
                         const uint8_t *executable, size_t executable_len,
                         const uint8_t *target, size_t target_len,
                         const uint8_t *user, size_t user_len, uint32_t number, uint64_t *session);
/* Nonzero for an SSH-enabled test build. Host/user are copied UTF-8, not NUL-terminated.
   Success queues an attempt; STARTED is sent only after authentication and Shell acceptance. */
int32_t fs_ssh_available(void);
int32_t fs_open_ssh(FS_Engine *engine, FS_Size size, const uint8_t *host, size_t host_len,
                    uint16_t port, const uint8_t *user, size_t user_len, uint64_t *session);
#define FS_MOSH_AUTH_PASSWORD 0
#define FS_MOSH_AUTH_AGENT 1
#define FS_MOSH_AUTH_INTERACTIVE 2
#define FS_MOSH_AUTH_PRIVATE_KEY 3
/* Direct Mosh: authenticate with the existing SSH challenges, then start the managed
   mosh-client under a PTY for the same session. Client is the absolute UTF-8 path to
   the trusted, executable bundled mosh-client, not an SSH wrapper or command line.
   STARTED indicates local client launch, not completion of its UDP handshake.
   SSH tools and forwards are unavailable. Returns FS_UNAVAILABLE without SSH. */
int32_t fs_open_mosh(FS_Engine *engine, FS_Size size, const uint8_t *host, size_t host_len,
                     uint16_t port, const uint8_t *user, size_t user_len, int32_t auth,
                     const uint8_t *client, size_t client_len, uint64_t *session);
/* One to four UTF-8 lines: canonical host, decimal port, username, and optional
   literal 'key', 'interactive', or 'agent', tab-separated. When omitted the hop
   uses password authentication. No authentication fallback or secrets in these
   lines. The order is first jump through final host; no trailing newline. */
int32_t fs_open_ssh_route(FS_Engine *engine, FS_Size size, const uint8_t *route, size_t length, uint64_t *session);
/* Extended SSH route open with optional pre-hop proxy URL ('socks5://[user:pass@]host:port'
   or 'http://[user:pass@]host:port'; pass NULL/0 for direct hop-0 connect) and optional
   SSH agent forwarding on Unix (agent_forwarding: 0 disabled, 1 enabled). */
int32_t fs_open_ssh_route_ex(FS_Engine *engine, FS_Size size, const uint8_t *route, size_t length,
                             const uint8_t *proxy_url, size_t proxy_len, int32_t agent_forwarding,
                             uint64_t *session);
/* Same route format and per-hop SSH challenges as fs_open_ssh_route. The final hop
   supports password, agent, or keyboard-interactive authentication. Only SSH uses
   the jump hosts; mosh-client connects directly to the target over UDP. The target
   must be locally resolvable and UDP-reachable for a routed bootstrap. The bundled
   client, STARTED, and SSH tools restrictions are the same as for fs_open_mosh. */
int32_t fs_open_mosh_route(FS_Engine *engine, FS_Size size, const uint8_t *route, size_t length,
                          const uint8_t *client, size_t client_len, uint64_t *session);
#define FS_SSH_DOCKER_PROBE 12
#define FS_SSH_DOCKER_LIST 13
#define FS_SSH_DOCKER_INSPECT 14
#define FS_SSH_DOCKER_START 15
#define FS_SSH_DOCKER_STOP 16
#define FS_SSH_AGENT_EXEC 17
#define FS_SSH_SFTP_CHMOD 18
#define FS_SSH_DEPLOY_KEY 19
#define FS_SSH_SERVER_OPS 20
#define FS_SSH_DOCKER_RESTART 21
#define FS_SSH_DOCKER_STATS 22
#define FS_SSH_CWD_PROBE 23
#define FS_SSH_FILE_TAIL_SLICE 24
#define FS_SSH_SYSTEMD_OPS 25
#define FS_SSH_CRONTAB_OPS 26
#define FS_SSH_FIREWALL_MATRIX 27
#define FS_SSH_NET_DIAG 28
/* Opens a child channel on the active SSH shell (no new authentication). The
   full lowercase hex container ID and the socket from the probe are copied.
   interactive=0 follows stdout/stderr for the last 100 lines and rejects input;
   interactive=1 opens a container /bin/sh with a PTY (write/resize supported).
   Each uses a regular engine session slot and STARTED/OUTPUT/final events.
   fs_close cancels only this child; ending the SSH shell ends its children. */
int32_t fs_open_docker(FS_Engine *engine, uint64_t parent, FS_Size size, int32_t interactive,
                       const uint8_t *container, size_t container_len,
                       const uint8_t *socket, size_t socket_len, uint64_t *session);
/* 0 metrics, 1 list, 2 mkdir, 3 rename, 4 download, 5 upload, 6 delete regular file,
   7 copy regular file (independent contents, no overwrite), 8 server facts (empty path and other),
   9 list directory page (Files lane). For 9, start with other empty and path set to the
   directory (empty means home); continue with path empty and other set to the exact
   cursor token returned by the previous page. Success is UTF-8: canonical absolute path
   + LF + opaque cursor token (or '-' at EOF) + LF + tab-separated rows:
   kind, size in bytes, modification time (Unix seconds), numeric owner UID, name.
   Missing size/time/UID is '-'; rows end with LF. Each page is at most 8192 bytes
   and 512 rows, and may have no rows even before EOF. Only the latest
   token is valid, in the same SSH session. A new listing (1 or 9), EOF, cancellation,
   session teardown, or 45 seconds idle closes/drops the cursor. Status 6 includes a
   missing, stale or expired cursor; status 8 includes a path or row too large to return.
   Cancel the in-flight page or use the ID that returned the current token to discard it.
   For 3 and 7, other is the destination. 10 copies up to the first 64 KiB of a
   regular file into an empty descriptor for content sniffing. Larger files are not
   an error; use 4 for the full download. 11 streams the draft from offset zero into
   same-directory staging, preserves owner and mode, and checks the remote contents
   against other (the lowercase SHA-256 hex of the original bytes) before publishing
   via OpenSSH atomic rename. The server must report the target size for verification.
   If the remote bytes already match the draft, 11 succeeds without renaming. Status 10
   means a detected conflicting remote change; SFTP v3 cannot make the check and rename
   atomic together. 10 and 11 require an absolute file path. Operations 4, 5, 10, and 11
   require a live regular-file descriptor (borrowed then duplicated); otherwise fd
   is -1. Docker operations only target a local Unix socket on the authenticated SSH host.
   12 probes Docker (empty fields), returning 'system' or 'rootless' followed by LF;
   use that socket name in other for 13–16. 13 lists containers in pages of 20
   (decimal offset in path, 0–480 in steps of 20). JSON rows contain ID, name,
   state, creation age and Docker status. Nonzero offsets include an overlap row;
   pages can include a lookahead row and are followed by
   FASTSHELL_DOCKER_END and LF. 14 inspects a container (one JSON object); 15 starts
   and 16 stops it (result 'ok' or 'stale', then LF). 14–16 take a full lowercase
   hex container ID in path. Docker output is at most 8192 bytes; at most three
   Docker jobs can be active across sessions.
   17 runs one caller-approved diagnostic on the existing authenticated SSH session.
   Path is a UTF-8 JSON array of 1–32 literal argv strings (max 4096 encoded bytes,
   1024 decoded bytes per string, no control characters). argv[0] is a command name
   or absolute path: each component starts with an ASCII letter, digit or underscore,
   and remaining characters are ASCII letters, digits, underscore, dot, plus or hyphen.
   Other is empty, or 'user-approved' for a command explicitly approved by the user.
   The command deadline is 180 seconds in either case. fd is -1.
   No PTY or stdin data (EOF); uses the server's default working directory and
   non-interactive shell, which must support POSIX quoting.
   Success (signal=0), even on nonzero remote exit, is u32 big-endian exit status,
   u8 flags (bit 0 stdout truncated, bit 1 stderr truncated), u16 big-endian stdout
   byte count, raw stdout, then raw stderr. At most 8192 bytes including the header.
   Failure has no frame: no verified result (status 1), timeout (2),
   exec rejected (3), invalid response (5), or combined channel output over 256 KiB (8).
   Cancellation via fs_cancel_ssh_tool (status 9 if cancelled) or SSH session
   teardown closes the channel best-effort, not necessarily the process.
   One operation per lane (files, metrics, facts, Docker, agent exec) in flight per
   active SSH session, except up to two opcode-4 downloads
   in the files lane when no other file operation owns it. At most three retained
   transfer slots across sessions. Metrics and facts submissions are rate-limited
   to one per 5 and 60 seconds respectively. IDs must be positive and not reused.
   The result event returns value=id, signal=operation status (0 success). Facts success
   contains UTF-8 key-tab-value-LF rows, independently optional: os, kernel, openssl,
   hostname, architecture, cpus (positive decimal logical CPU count).
   Transfers can emit coalesced progress events before the result. In a progress event,
   value=id, signal=1 for known total or 0 for unknown total, and the payload is two
   big-endian uint64_t values: bytes copied and total bytes (zero if unknown).
   Progress only describes copying; the result confirms success/publication. */
int32_t fs_ssh_tool(FS_Engine *engine, uint64_t session, int32_t id, int32_t operation,
                    const uint8_t *path, size_t path_len, const uint8_t *other, size_t other_len, int32_t fd);
int32_t fs_cancel_ssh_tool(FS_Engine *engine, uint64_t session, int32_t id);
/* Active SSH session only. IDs are positive; family is IPv4 (0) or IPv6 (1).
   Local address is always loopback; port 0 lets the OS assign a port. Destination
   host is copied from UTF-8 and connected by the final SSH host on client accept.
   Success means locally bound, not that the destination is reachable. */
int32_t fs_start_forward(FS_Engine *engine, uint64_t session, int32_t id, int32_t ipv6,
                         uint16_t local_port, const uint8_t *host, size_t host_len,
                         uint16_t remote_port, uint16_t *bound);
/* Loopback SOCKS5 TCP CONNECT listener; no auth or UDP. The final SSH host
   resolves any supplied DNS name. Same family/port arguments as local forwarding. */
int32_t fs_start_dynamic_forward(FS_Engine *engine, uint64_t session, int32_t id, int32_t ipv6,
                                 uint16_t port, uint16_t *bound);
/* Request a loopback listener on the final SSH server; the server controls its actual
   binding. Each client connects to the corresponding local loopback family and target port.
   FS_OK only queues the request. Port 0 requests allocation by the server. */
int32_t fs_start_remote_forward(FS_Engine *engine, uint64_t session, int32_t id, int32_t ipv6,
                                uint16_t port, uint16_t target);
/* Stop is asynchronous. Status is NOT_FOUND after the rule has fully retired.
   last_error: 0 none, 1 target refused/unavailable, 2 open timeout, 3 relay I/O or
   idle, 4 local listener failure, 5 remote listen request refused. */
int32_t fs_stop_forward(FS_Engine *engine, uint64_t session, int32_t id);
int32_t fs_forward_status(FS_Engine *engine, uint64_t session, int32_t id, FS_ForwardStatus *out);
/* Also reports the bound port, or zero if the remote listener has not been confirmed. */
int32_t fs_forward_status_with_port(FS_Engine *engine, uint64_t session, int32_t id,
                                    FS_ForwardStatus *out, uint16_t *port);
/* Challenge IDs are scoped to the session and accepted once. Cancel via fs_close.
   Password bytes are copied on success, at most 4096 UTF-8 bytes, never held in an event. */
int32_t fs_ssh_approve_host(FS_Engine *engine, uint64_t session, int32_t challenge);
int32_t fs_ssh_password(FS_Engine *engine, uint64_t session, int32_t challenge,
                        const uint8_t *bytes, size_t length);
/* Reply to one KEYBOARD_INTERACTIVE round. The event payload starts with a
   one-byte prompt count (0–16), then name and instructions (each u16 big-endian
   length + UTF-8), then each prompt (byte 0/1 for echo + length-prefixed UTF-8).
   Reply with one length-prefixed UTF-8 string per prompt, in order (4096 bytes
   max each, including support for empty answers). For zero prompts pass NULL/0.
   Event and reply payloads are each bounded by FS_SSH_MAX_AUTH_PAYLOAD_BYTES.
   Answers are never included in events. A subsequent round has a new ID. */
int32_t fs_ssh_keyboard_response(FS_Engine *engine, uint64_t session, int32_t challenge,
                                 const uint8_t *bytes, size_t length);
/* Reply to an AGENT challenge with no event payload. NULL/0 chooses the process
   SSH_AUTH_SOCK. Otherwise pass an explicitly approved absolute local socket
   path (UTF-8); no path is exported and there is no agent forwarding. */
int32_t fs_ssh_agent(FS_Engine *engine, uint64_t session, int32_t challenge,
                     const uint8_t *path, size_t length);
/* Reply to a PRIVATE_KEY challenge after approving that hop's host key. FS_OK means
   the bytes were copied and the challenge consumed; validation/auth result is async.
   Key length is 1–FS_SSH_MAX_PRIVATE_KEY_BYTES. Passphrase is optional (NULL/0 when
   absent), with at most FS_SSH_MAX_KEY_PASSPHRASE_BYTES opaque bytes. File bytes and
   passphrase are never included in events or sent to the server. */
int32_t fs_ssh_private_key(FS_Engine *engine, uint64_t session, int32_t challenge,
                           const uint8_t *key, size_t length,
                           const uint8_t *passphrase, size_t passphrase_length);
/* Same input bounds and supported types as authentication. Synchronously checks an
   OpenSSH or PEM (PKCS#1 RSA, PKCS#8 unencrypted/encrypted, SEC1 EC) private-key file
   (Ed25519, ECDSA P-256/P-384/P-521, or RSA; encrypted OpenSSH keys with 1–512 bcrypt
   rounds supported). RSA authentication uses SHA-2 only.
   No network or engine needed; call off the UI thread.
   Returns FS_OK, FS_INVALID for invalid pointer/length arguments, FS_UNAVAILABLE
   without SSH support, or FS_KEY_* for key errors. */
int32_t fs_ssh_validate_private_key(const uint8_t *key, size_t length,
                                    const uint8_t *passphrase, size_t passphrase_length);
/* Copies input before returning. WOULD_BLOCK accepts none; retry after INPUT_READY.
   A zero-length write may pass NULL; a write may contain at most 128 KiB. */
int32_t fs_write(FS_Engine *engine, uint64_t session, const uint8_t *bytes, size_t length);
int32_t fs_resize(FS_Engine *engine, uint64_t session, FS_Size size);
int32_t fs_close(FS_Engine *engine, uint64_t session);

/* One consumer and at most one retained batch per engine. Budget: 8–64 KiB,
   timeout: 0–60000 ms. A successful batch remains readable until released. */
int32_t fs_wait_batch(FS_Engine *engine, uint32_t max_bytes, uint32_t timeout_ms, FS_Batch **out);
size_t fs_batch_count(const FS_Batch *batch);
/* bytes borrow the batch. For SSH_CHALLENGE, value is the challenge ID and signal
   is the prompt kind; hop is the zero-based route index (-1 for other events).
   HOST_KEY payload is UTF-8 fingerprint, LF, then public key in OpenSSH format;
   PASSWORD and PRIVATE_KEY have no payload and follow approval of that hop's host
   key. For SSH_TOOL_RESULT and SSH_TOOL_PROGRESS see fs_ssh_tool. Otherwise value
   is the exit code (-1 if absent) or failure kind and signal is the terminating
   signal (0 if none).
   Session IDs are never reused within an engine. */
int32_t fs_batch_at(const FS_Batch *batch, size_t index, FS_Event *out);
void fs_release_batch(FS_Batch *batch);

/* Shutdown is thread-safe and wakes fs_wait_batch. Destroy exactly once off the
   UI thread, after returning all batches and ending concurrent engine calls. */
int32_t fs_shutdown(FS_Engine *engine);
void fs_engine_destroy(FS_Engine *engine);

/* Independent desktop ABI (desktop app builds only). */
typedef struct RdpSession FS_RDPSession;
typedef struct RdpFrame FS_RDPFrame;
typedef struct {
    const char *host;
    uint16_t port;
    const char *user;
    const char *domain;
    const char *password;
    const char *ca_pem;
    uint8_t trust_mode; /* 0: strict CA validation; 1: explicit certificate fingerprint */
    const char *fingerprint; /* NULL or 64 lowercase hex digits of the pinned SHA-256 */
} FS_RDPOptions;

typedef struct {
    uint8_t kind, flags;
    uint16_t code, x, y;
    int16_t delta;
} FS_RDPInput;

typedef struct {
    uint16_t width, height;
    const uint8_t *bytes;
    size_t length;
} FS_RDPFrameInfo;

typedef struct {
    uint64_t received_bytes, sent_bytes, published_frames;
    uint16_t width, height;
} FS_RDPStats;

#define FS_RDP_CONNECTING 1
#define FS_RDP_NEGOTIATING 2
#define FS_RDP_VERIFYING 3
#define FS_RDP_AUTHENTICATING 4
#define FS_RDP_ACTIVE 5
#define FS_RDP_DISCONNECTED 6
#define FS_RDP_NETWORK 7
#define FS_RDP_PROTOCOL 8
#define FS_RDP_CERTIFICATE 9
#define FS_RDP_AUTHENTICATION 10
#define FS_RDP_TIMEOUT 11
#define FS_RDP_CONFIRM_CERTIFICATE 12
#define FS_RDP_FINGERPRINT_LENGTH 64

#define FS_RDP_MOVE 1
#define FS_RDP_BUTTON 2
#define FS_RDP_WHEEL 3
#define FS_RDP_SCAN 4
#define FS_RDP_UNICODE 5
#define FS_RDP_RELEASE_ALL 6
#define FS_RDP_SHORTCUT 7
#define FS_RDP_RESIZE 8

/* Copies NUL-terminated UTF-8 before return. Only fingerprint is nullable; domain
   and ca_pem may be empty. A fingerprint is accepted only in mode 1, and ca_pem
   must be empty in that mode. NULL result means invalid input or failure to start. */
FS_RDPSession *fs_rdp_open(const FS_RDPOptions *options);
/* Like fs_rdp_open, but overrides the TLS SNI and X.509 Strict-CA SAN verification host
   when tls_server_name is non-NULL and non-empty (e.g. when options->host is 127.0.0.1
   over a local SSH or Kubernetes tunnel). */
FS_RDPSession *fs_rdp_open_with_sni(const FS_RDPOptions *options, const char *tls_server_name);
int32_t fs_rdp_phase(const FS_RDPSession *session);
/* Active-session metrics. Bytes count TCP payload including TLS overhead; frames
   count changed desktops published by the renderer. Returns 0 when inactive. */
int32_t fs_rdp_stats(const FS_RDPSession *session, FS_RDPStats *out);
/* While confirming, copy 64 lowercase hex digits plus NUL to out (capacity >= 65).
   Confirm only the exact string shown to the user. Both return 1 on success and
   0 when invalid or no longer pending. Confirmation unblocks NLA on this TLS socket. */
int32_t fs_rdp_pending_fingerprint(const FS_RDPSession *session, char *out, size_t capacity);
int32_t fs_rdp_confirm_fingerprint(const FS_RDPSession *session, const char *fingerprint);
/* Flags: 1 is down for buttons and keys, horizontal for wheel; 0 is up/vertical.
   Buttons: left=1, right=2, middle=3. Extended scan codes use prefix 0xE0.
   Unicode events carry UTF-16 code units; shortcuts: SAS=1, Win=2, Win+R=3, Alt+Tab=4,
   Ctrl+V=5, Ctrl+C=6. */
void fs_rdp_input(const FS_RDPSession *session, FS_RDPInput input);
/* Enqueues a dynamic remote desktop resolution/scale change via DisplayControl DVC
   (equivalent to FS_RDPInput kind=8: width 320..=4096 even-aligned, height 240..=4096
   even-aligned, scale 100..=500% or 0 for 100%). Returns 1 when accepted, 0 when
   arguments are out of range or the session is not active. */
int32_t fs_rdp_request_resolution(const FS_RDPSession *session, uint16_t width,
                                  uint16_t height, uint16_t scale);

#define FS_RDP_CLIP_TEXT 1
#define FS_RDP_CLIP_FILES 2
#define FS_RDP_CLIP_SENT 1
#define FS_RDP_CLIP_PASTE 2
#define FS_RDP_CLIP_RECEIVED_TEXT 3
#define FS_RDP_CLIP_RECEIVED_FILES 4
#define FS_RDP_CLIP_UNAVAILABLE 5
#define FS_RDP_CLIP_INVALID 6
#define FS_RDP_CLIP_REJECTED 7
#define FS_RDP_CLIP_TIMEOUT 8
#define FS_RDP_CLIP_MAX_TEXT 1048576
#define FS_RDP_CLIP_MAX_FILES 16

typedef struct FS_RDPClipboardResult FS_RDPClipboardResult;
/* Only the foreground RDP presentation may set focus. Losing focus revokes the
   advertised local offer and discards pending work. Capability bits describe the
   negotiated channel, not which formats the peer has copied. */
void fs_rdp_clipboard_focus(const FS_RDPSession *session, bool focused);
/* Revoke local offers while allowing a gesture-authorized incoming transfer. */
void fs_rdp_clipboard_suspend(const FS_RDPSession *session);
uint64_t fs_rdp_clipboard_revision(const FS_RDPSession *session);
bool fs_rdp_clipboard_receive_revision(const FS_RDPSession *session, uint64_t revision);
uint8_t fs_rdp_clipboard_capabilities(const FS_RDPSession *session);
/* Copies inputs before return. Only one operation may be outstanding. If paste
   is true, the completion asks the foreground view to send Ctrl+V after ACK. */
bool fs_rdp_clipboard_send_text(const FS_RDPSession *session, const uint8_t *utf8, size_t length, bool paste);
bool fs_rdp_clipboard_send_files(const FS_RDPSession *session, const char *const *paths, size_t count, bool paste);
bool fs_rdp_clipboard_receive(const FS_RDPSession *session);
/* Take one completion or NULL. Borrowed C strings and any received files are
   valid only while their result lease exists, including after session teardown. */
FS_RDPClipboardResult *fs_rdp_clipboard_take(const FS_RDPSession *session, uint8_t *kind, size_t *count);
const char *fs_rdp_clipboard_text(const FS_RDPClipboardResult *result);
const char *fs_rdp_clipboard_path(const FS_RDPClipboardResult *result, size_t index);
void fs_rdp_clipboard_release(FS_RDPClipboardResult *result);
/* Takes the latest complete, top-to-bottom RGBA32 frame or NULL. Bytes remain
   valid until the lease is released, including after the session is destroyed. */
FS_RDPFrame *fs_rdp_take_frame(const FS_RDPSession *session, FS_RDPFrameInfo *out);
void fs_rdp_frame_release(FS_RDPFrame *frame);
/* Cancel is nonblocking. Call destroy exactly once, after other calls on the
   session have stopped, on a background thread; it joins the worker. */
void fs_rdp_cancel(const FS_RDPSession *session);
void fs_rdp_destroy(FS_RDPSession *session);

/* --- PuTTY .ppk (v2/v3 Argon2) Conversion & Pure-Rust ZMODEM (rz/sz) Extensions --- */

/* Converts a PuTTY .ppk (v2 or v3, unencrypted, AES-256-CBC, or Argon2-encrypted)
   private key into canonical unencrypted OpenSSH PEM ('-----BEGIN OPENSSH PRIVATE KEY-----').
   Writes the required or copied UTF-8 byte length to *out_len. If out_pem is NULL or
   out_capacity < *out_len, returns FS_LIMIT without writing out_pem. */
int32_t fs_ssh_convert_ppk_to_openssh(const uint8_t *ppk, size_t ppk_len,
                                      const uint8_t *passphrase, size_t passphrase_len,
                                      uint8_t *out_pem, size_t out_capacity,
                                      size_t *out_len);

typedef struct FsZmodemDetector FS_ZmodemDetector;
typedef struct FsZmodemSession FS_ZmodemSession;

typedef struct {
    uint64_t file_bytes_done;
    uint64_t file_bytes_total;
    uint32_t files_completed;
    uint32_t files_total;
} FS_ZmodemProgress;

#define FS_ZMODEM_NONE 0
#define FS_ZMODEM_DOWNLOAD 1 /* Remote `sz` (ZRQINIT): wants to send file(s) to local Mac */
#define FS_ZMODEM_UPLOAD 2   /* Remote `rz` (ZRINIT): waiting to receive file(s) from local Mac */

#define FS_ZMODEM_STATUS_RUNNING 0
#define FS_ZMODEM_STATUS_COMPLETED 1
#define FS_ZMODEM_STATUS_ABORTED 2
#define FS_ZMODEM_STATUS_FAILED 3

FS_ZmodemDetector *fs_zmodem_detector_create(void);
void fs_zmodem_detector_reset(FS_ZmodemDetector *detector);
void fs_zmodem_detector_destroy(FS_ZmodemDetector *detector);
int32_t fs_zmodem_detector_feed(FS_ZmodemDetector *detector, const uint8_t *bytes, size_t len,
                                uint8_t *out_zf0, size_t *out_prefix_len);

int32_t fs_zmodem_start_receive(const uint8_t *save_dir, size_t save_dir_len, int32_t overwrite,
                                FS_ZmodemSession **out_session);
int32_t fs_zmodem_start_send(const uint8_t *paths_utf8, size_t paths_len, uint8_t initial_zf0,
                             FS_ZmodemSession **out_session);
int32_t fs_zmodem_session_feed(FS_ZmodemSession *session, const uint8_t *bytes, size_t len,
                               int32_t *out_status);
int32_t fs_zmodem_session_take_outgoing(FS_ZmodemSession *session, uint8_t *out_buf,
                                        size_t out_capacity, size_t *out_len);
int32_t fs_zmodem_session_progress(const FS_ZmodemSession *session, FS_ZmodemProgress *out_progress,
                                   uint8_t *name_buf, size_t name_capacity, size_t *out_name_len);
int32_t fs_zmodem_abort_sequence(uint8_t *out_buf, size_t out_capacity, size_t *out_len);
void fs_zmodem_session_destroy(FS_ZmodemSession *session);

/* ============================================================================
 * FastShell Zero-Trust Local MCP Bridge & CLI Gateway C-FFI
 * ============================================================================ */

typedef struct FsMcpBridge FS_MCPBridge;
typedef struct FsMcpBuffer FS_MCPBuffer;

/* Non-blocking host dispatch callback invoked when an authenticated, policy-checked
   MCP/CLI request arrives at the local loopback bridge. Copy request_json before
   returning and resolve asynchronously via fs_mcp_bridge_complete(). */
typedef void (*FS_MCPDispatchCallback)(void *userdata, uint64_t request_id,
                                       const uint8_t *request_json, size_t request_len);

const uint8_t *fs_mcp_buffer_bytes(const FS_MCPBuffer *buffer);
size_t fs_mcp_buffer_len(const FS_MCPBuffer *buffer);
void fs_mcp_buffer_free(FS_MCPBuffer *buffer);

int32_t fs_mcp_bridge_start(const uint8_t *app_data_dir, size_t app_data_dir_len,
                            const uint8_t *config_json, size_t config_json_len,
                            FS_MCPDispatchCallback callback, void *userdata,
                            FS_MCPBridge **out);
int32_t fs_mcp_bridge_complete(FS_MCPBridge *bridge, uint64_t request_id, int32_t is_ok,
                               const uint8_t *result_json, size_t result_json_len);
int32_t fs_mcp_bridge_update_config(FS_MCPBridge *bridge, const uint8_t *config_json,
                                     size_t config_json_len);
int32_t fs_mcp_bridge_status_json(const FS_MCPBridge *bridge, const uint8_t *app_data_dir,
                                  size_t app_data_dir_len, FS_MCPBuffer **out);
void fs_mcp_bridge_stop(FS_MCPBridge *bridge);

int32_t fs_mcp_config_load_json(const uint8_t *app_data_dir, size_t app_data_dir_len,
                                FS_MCPBuffer **out);
int32_t fs_mcp_config_save_json(const uint8_t *app_data_dir, size_t app_data_dir_len,
                                const uint8_t *config_json, size_t config_json_len);
int32_t fs_mcp_audit_list_json(const uint8_t *app_data_dir, size_t app_data_dir_len,
                               uint32_t limit, FS_MCPBuffer **out);
int32_t fs_mcp_audit_clear(const uint8_t *app_data_dir, size_t app_data_dir_len);
int32_t fs_mcp_client_snippet_json(const uint8_t *client_kind, size_t client_kind_len,
                                   const uint8_t *fs_bin_path, size_t fs_bin_path_len,
                                   FS_MCPBuffer **out);
int32_t fs_mcp_redact_utf8(const uint8_t *input, size_t input_len, FS_MCPBuffer **out);
int32_t fs_mcp_offline_filesql_json(const uint8_t *files_json, size_t files_json_len,
                                    const uint8_t *sql, size_t sql_len, uint32_t limit,
                                    FS_MCPBuffer **out);
int32_t fs_mcp_offline_netdiag_json(const uint8_t *host, size_t host_len, uint16_t port,
                                    int32_t inspect_tls, FS_MCPBuffer **out);

/* DuckDB Federated SQL Analytics Engine, hosted out-of-process by the on-demand `duckdb.fsplugin`
   daemon (`fastshell-plugin-duckdb --daemon`, protocol 1) via `fastshell-filesql-client`. */
typedef struct FsFileSqlSession FS_FileSQLSession;

/* Opens a persistent logical DuckDB session handle. Lazy: no plugin process is spawned until the
   first fs_filesql_session_call(); a missing plugin is reported there as
   `{"ok":false,"code":"DUCKDB_PLUGIN_NOT_INSTALLED","error":"..."}` (also `DUCKDB_PLUGIN_INVALID`,
   `DUCKDB_PLUGIN_CRASHED`, `DUCKDB_PLUGIN_IO`). */
int32_t fs_filesql_session_open(FS_FileSQLSession **out);

/* Destroys the session and cleans up any session-owned staging files. */
void fs_filesql_session_close(FS_FileSQLSession *session);

/* Executes a JSON-encoded command against the persistent DuckDB session and writes a
   newly allocated NUL-terminated UTF-8 JSON response string (`{"ok":true,"data":...}`
   or `{"ok":false,"error":"..."}`) to *out_json (with optional byte length in *out_len).
   Release *out_json via fs_filesql_string_free(). */
int32_t fs_filesql_session_call(FS_FileSQLSession *session,
                                const uint8_t *request_json,
                                size_t request_len,
                                char **out_json,
                                size_t *out_len);

void fs_filesql_string_free(char *ptr);

#ifdef __cplusplus
}
#endif
#endif
