/* MacGet download engine: C interface to the Rust core (engine/macget-ffi).
 *
 * Messages are JSON, one object each; `type` names commands and events.
 * Shapes: engine/macget-ffi/src/wire.rs, torrent_wire.rs and the fixtures.
 *
 * Events arrive on an engine thread, one at a time per session, terminal
 * event (done, stopped, failed) last; then the handle is gone. The event
 * string is valid only during the callback. No function unwinds or aborts
 * into the caller.
 */
#ifndef MACGET_H
#define MACGET_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MG_OK 0
#define MG_UNKNOWN_HANDLE (-1)
#define MG_BAD_JSON (-2)
#define MG_INTERNAL (-3)

typedef void (*mg_event_callback)(void *user, uint64_t handle, const char *event_json);
typedef void (*mg_log_callback)(const char *line);

/* Engine version, static. */
const char *mg_version(void);

/* Starts a session from a JSON spec ({"url": ..., ...}). Returns its handle,
 * or 0 when the spec is invalid (then no callback comes). `callback` and
 * `user` must stay valid until the terminal event. */
uint64_t mg_start(const char *spec_json, mg_event_callback callback, void *user);

/* Sends {"type":"begin"|"set_connections"|"set_links"|"set_route"|"cancel", ...}.
 * A torrent takes {"type":"set_files"|"cancel", ...}.
 * MG_OK, or one of MG_UNKNOWN_HANDLE (finished or never started), MG_BAD_JSON, MG_INTERNAL. */
int mg_send(uint64_t handle, const char *command_json);

/* Process-wide speed limit in bytes per second; 0 removes it. */
void mg_set_rate_limit(uint64_t bytes_per_sec);

/* Engine log lines to `callback` (any thread; never header values or
 * credentials). NULL restores the default (stderr with MACGET_RS_DEBUG=1). */
void mg_set_log(mg_log_callback callback);

/* Torrents. Open first; `mg_torrents_open` and `mg_torrents_close` block, so
 * keep them off the main thread. Open returns the port peers can reach us on,
 * 0 when there is none, MG_BAD_JSON or MG_INTERNAL; when already open it only
 * takes the speed limits. Close ends every torrent with its terminal event. */
int mg_torrents_open(const char *options_json);
void mg_torrents_close(void);

/* Bytes per second for all torrents together; 0 removes a limit. */
void mg_torrents_set_limits(uint64_t upload, uint64_t download);

/* Like mg_start, for a torrent. 0 when the spec is invalid or torrents aren't
 * open. The terminal event is done, stopped or failed. */
uint64_t mg_torrent_start(const char *spec_json, mg_event_callback callback, void *user);

#ifdef __cplusplus
}
#endif

#endif
