#ifndef FASTSHELL_CORE_H
#define FASTSHELL_CORE_H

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

#define FS_ABI_VERSION 6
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

uint32_t fs_abi_version(void);
int32_t fs_engine_create(uint32_t expected_version, FS_Engine **out);
int32_t fs_open_local(FS_Engine *engine, FS_Size size, uint64_t *session);
/* Nonzero for an SSH-enabled test build. Host/user are copied UTF-8, not NUL-terminated.
   Success queues an attempt; STARTED is sent only after authentication and Shell acceptance. */
int32_t fs_ssh_available(void);
int32_t fs_open_ssh(FS_Engine *engine, FS_Size size, const uint8_t *host, size_t host_len,
                    uint16_t port, const uint8_t *user, size_t user_len, uint64_t *session);
/* One to four UTF-8 lines: canonical host, decimal port, username, and optional
   literal 'key', tab-separated. Without 'key' the hop uses password authentication;
   'key' selects private-key authentication with no password fallback. No secrets in
   these lines. The order is first jump through final host; no trailing newline. */
int32_t fs_open_ssh_route(FS_Engine *engine, FS_Size size, const uint8_t *route, size_t length, uint64_t *session);
/* 0 metrics, 1 list, 2 mkdir, 3 rename, 4 download, 5 upload, 6 delete regular file,
   7 copy regular file (independent contents, no overwrite), 8 server facts (empty path and other),
   9 list directory page (Files lane). For 9, start with other empty and path set to the
   directory (empty means home); continue with path empty and other set to the exact
   cursor token returned by the previous page. Success is UTF-8: canonical absolute path
   + LF + opaque cursor token (or '-' at EOF) + LF + legacy listing rows. Each page is at
   most 8192 bytes and 512 rows, and may have no rows even before EOF. Only the latest
   token is valid, in the same SSH session. A new listing (1 or 9), EOF, cancellation,
   session teardown, or 45 seconds idle closes/drops the cursor. Status 6 includes a
   missing, stale or expired cursor; status 8 includes a path or row too large to return.
   Cancel the in-flight page or use the ID that returned the current token to discard it.
   For 3 and 7, other is the destination. 4 and 5 require a live regular-file descriptor
   (borrowed then duplicated); otherwise fd is -1. One operation per lane (files, metrics,
   facts) in flight per active SSH session. Metrics and facts submissions are rate-limited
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
/* Stop is asynchronous. Status is NOT_FOUND after the rule has fully retired.
   last_error: 0 none, 1 channel refused/unavailable, 2 open timeout,
   3 relay I/O or idle, 4 local listener failure. No payloads are reported. */
int32_t fs_stop_forward(FS_Engine *engine, uint64_t session, int32_t id);
int32_t fs_forward_status(FS_Engine *engine, uint64_t session, int32_t id, FS_ForwardStatus *out);
/* Challenge IDs are scoped to the session and accepted once. Cancel via fs_close.
   Password bytes are copied on success, at most 4096 UTF-8 bytes, never held in an event. */
int32_t fs_ssh_approve_host(FS_Engine *engine, uint64_t session, int32_t challenge);
int32_t fs_ssh_password(FS_Engine *engine, uint64_t session, int32_t challenge,
                        const uint8_t *bytes, size_t length);
/* Reply to a PRIVATE_KEY challenge after approving that hop's host key. FS_OK means
   the bytes were copied and the challenge consumed; validation/auth result is async.
   Key length is 1–FS_SSH_MAX_PRIVATE_KEY_BYTES. Passphrase is optional (NULL/0 when
   absent), with at most FS_SSH_MAX_KEY_PASSPHRASE_BYTES opaque bytes. File bytes and
   passphrase are never included in events or sent to the server. */
int32_t fs_ssh_private_key(FS_Engine *engine, uint64_t session, int32_t challenge,
                           const uint8_t *key, size_t length,
                           const uint8_t *passphrase, size_t passphrase_length);
/* Same input bounds and supported types as authentication. Synchronously checks an
   OpenSSH private-key file (Ed25519 or ECDSA P-256/P-384/P-521; bcrypt-encrypted keys
   with 1–128 rounds supported). No network or engine needed; call off the UI thread.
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

#ifdef __cplusplus
}
#endif
#endif
