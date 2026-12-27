# `eu-esp` Architecture, Philosophy, and Lifecycle

> A didactic guide explaining how **ESP (Euphoria Server Pages)** works under the hood, how it leverages **Threaded Euphoria**'s native multithreading model, and why each design decision was made.

---

## 1. Philosophy

ESP is built around four core principles:

1. **Classic-ASP simplicity:** Mix HTML and Euphoria inside `.esp` files using only four tags (`<% %>`, `<%= %>`, `<%== %>`, `<%@ include %>`) and one direct API (`req_*`, `res_*`, `session_*`, `app_*`). No artificial API layers or boilerplate.
2. **Secure by default:**
   - `<%= expr %>` automatically HTML-escapes output to prevent XSS (`&`, `<`, `>`, `"`, `'`).
   - `esp_safe_filename()` strips path traversal (`../`, `\`), NUL bytes, invalid characters, and Windows reserved device names.
   - Static file serving validates path segments and `canonical_path()` to prevent directory escapes.
   - Fatal route errors (`crash()`) are isolated via `THREAD_CRASH_ISOLATE` and converted into HTTP `500` responses without taking down the server.
3. **Lock-free hot path with native threads:** In `ESP_PROD`, requests run on native OS worker threads (`std/thread.e`). Per-request context is naturally isolated by the VM's per-thread snapshot.
4. **Single portable executable deployment:** The same app that hot-reloads in `ESP_DEV` compiles via `tools/esp_build.ex` into a **single binary** (`ESP_PROD_BUNDLE`) containing the server, C-translated `.esp` pages, and static assets inside an `"ESP1"` binary overlay.

---

## 2. Repository Anatomy

| File | Responsibility |
| :--- | :--- |
| `include/ext/esp/server.e` | HTTP/1.1 `accept()` loop, buffered channel (`chan_create`), worker pool, routing, middleware, request/response parsing and serialization, static files (`ETag`/`304`), `ESP_DEV` and `ESP_PROD` dispatch. |
| `include/ext/esp/http.e` | Per-thread/request API (`req_*`, `res_*`, `session_*`, `app_*`, uploads, `html_escape`, `url_encode`, `url_decode`, `esp_safe_filename`). |
| `include/ext/esp/multipart.e` | Safe `multipart/form-data` parser enforcing `max_upload_bytes`, writing unique temp files in `upload_tmp_dir`, and cleaning up unsaved uploads. |
| `include/ext/esp/compiler.e` | `.esp` → `.e` preprocessor (with `-- @esp:<file>:<line>` markers and circular `<%@ include %>` detection) and `routes_gen.e` generator. |
| `include/ext/esp/overlay.e` | `"ESP1"` binary overlay packager and runtime reader with lock-free `shared_freeze()` caching for small assets and on-demand `seek` reads for large ones. |
| `include/ext/esp/mdns.e` | Standalone mDNS (RFC 6762) and DNS-SD (RFC 6763) responder/resolver built strictly on `std/net/socket.e` + `std/thread.e` (zero coupling with HTTP modules). |
| `tools/esp_build.ex` | CLI builder that transpiles pages, invokes `euc -D ESP_PROD_BUNDLE`, and appends the `"ESP1"` overlay (requires explicit `<app_dir>` or `--server`/`--pages`; prints help with no arguments). |

---

## 3. Request Lifecycle (Step by Step)

```mermaid
sequenceDiagram
    participant C as HTTP Client
    participant A as Accept Thread (esp_start)
    participant Q as Buffered Channel (chan)
    participant W as Worker Thread (std/thread)
    participant T as Isolated Thread (try_call)
    participant S as Shared State (smap / shared_var)

    C->>A: TCP Connection
    A->>A: select(100ms) + accept()
    A->>Q: chan_send({client_sock, client_ip})
    Q->>W: chan_recv()
    W->>W: read_http_request() (headers, query, form, multipart)
    alt Explicit or compiled route (ESP_PROD_BUNDLE)
        W->>T: try_call(run_isolated_dispatch)
        T->>T: Middlewares + Handler (private ctx_* snapshot)
        T->>S: app_inc / app_set / session_set (optional)
        T-->>W: {TRY_OK, {status, headers, cookies, body}} or {TRY_ERROR, msg}
        W->>W: esp_ctx_cleanup_uploads()
    else .esp page in ESP_DEV
        W->>W: Check mtime/size/hash of page + includes
        W->>W: Transpile to .esp_cache/ if changed
        W->>W: Execute isolated `eui` subprocess (std/process.e)
        W->>W: Read .res IPC file, map errors to .esp line, sync session/app
        W->>W: Clean unsaved uploads
    else Static asset
        W->>W: Lookup in ESP1 overlay (shared_freeze/seek) or disk
        W->>W: Compare If-None-Match -> 304 or 200 + ETag
    end
    W->>C: serialize_response() + send_all() + close()
```

### Detailed Stages

1. **Startup (`esp_start`):**
   - Sets crash policy to `THREAD_CRASH_ISOLATE`.
   - When compiled with `-D ESP_PROD_BUNDLE` (or when an `"ESP1"` footer is detected in `command_line()[1]`), loads the overlay index and freezes small assets with `shared_freeze()`.
   - Opens a TCP socket (`AF_INET`, `SOCK_STREAM`, `SO_REUSEADDR`), calls `bind()` and `listen(128)`.
   - Copies server config into `w_*` module variables **before** spawning workers so every thread inherits a ready-to-use snapshot.
   - Creates the buffered channel (`num_workers * 16 + 32`) and starts the native OS worker pool.
2. **Accept & dispatch:**
   - The accept loop uses `sockets:select()` with a `100ms` timeout so `esp_stop(srv)` wakes it promptly.
   - Each accepted connection is queued as `{client_sock, client_ip}` on the channel.
3. **Reading & parsing (`read_http_request`):**
   - Reads headers until `\r\n\r\n` (or `\n\n`), capping headers at `64 KiB` (HTTP `431`).
   - Validates the request line (`METHOD TARGET HTTP/1.x`), splits path and query string, decodes `%XX`, and lowercases header names.
   - Reads `Content-Length` enforcing `max_body_bytes` (HTTP `413`).
   - Parses `application/x-www-form-urlencoded` into `form`.
   - Delegates `multipart/form-data` to `esp_parse_multipart()`, storing uploaded files under `upload_tmp_dir` with sanitized filenames.
4. **Resolution priority:**
   1. Registered routes (`esp_route` or `routes_gen.e`): `exact method + exact path` → `"*" + exact path` → `exact method + :param` → `"*" + :param`.
   2. `.esp` pages under `pages_dir` (in `ESP_DEV` only; blocks `partials/`, `_*.esp`, and `..`).
   3. Static assets: `"ESP1"` overlay first, then explicit `esp_static()` mounts and `static_dir`.
   4. `404 Not Found`.
5. **Execution & cleanup:**
   - In `ESP_PROD`, middlewares and the route handler execute inside `try_call()`.
   - Even if the handler calls `crash()`, `esp_ctx_cleanup_uploads()` deletes every temp upload not moved by `req_file_save()`.
   - Responses are serialized (`Content-Length`, `Content-Type`, `Set-Cookie`, `Connection: close`) and transmitted with a looped `send_all()` to handle partial TCP writes.
6. **Graceful shutdown (`esp_stop`):**
   - Sets `stop_sv` (`shared_set`), closes the listening socket, closes the channel (`chan_close`), joins all worker threads (`thread_join`), and destroys the channel (`chan_destroy`).

---

## 4. Threading Model & Fault Isolation

In **Threaded Euphoria**, every thread created by `thread_create()` receives an **isolated snapshot** of all global and module-level variables from its parent thread — while **C-level handles** (`shared_create`, `mutex_create`, `chan_create`, `shared_freeze`, `smap_create`) are shared across all threads.

ESP turns this into a clean concurrency architecture:

| State | Storage | Locking Needed? | Why |
| :--- | :--- | :---: | :--- |
| `ctx_method`, `ctx_path`, `ctx_query`, `ctx_res_body`, etc. | Module variables (per-thread snapshot) | **No** | Each worker and each `try_call()` owns a private copy; `esp_ctx_reset()` clears and reuses maps across requests. |
| Small `"ESP1"` overlay assets | `shared_freeze()` | **No** | Immutable shared memory (*lock-free*) across all workers. |
| Large `"ESP1"` overlay assets | Disk (`open` + `seek` + `get_bytes`) | **No** | Each read opens its own file descriptor; zero offset contention. |
| `app_inc(key, delta)` | `shared_var` (`shared_add()`) | **Atomic** | Calls `shared_add()` directly after double-checked first-time creation under `g_app_init_mtx`. |
| `app_get` / `app_set` | `std/sync/map.e` (16 shards) | **Sharded** | Low contention across concurrent workers. |
| `session_*` | `std/sync/map.e` + `g_session_mtx` | **Short mutex** | Serializes read-modify-write when two concurrent requests share the **same** `ESP_SID`. |

### Cross-Thread Rule for `std/map.e`

In Euphoria, a `std/map.e` handle is an **integer index** into `eumem:ram_space`, which is thread-local. Because of that, **ESP never passes or returns `std/map` handles across `try_call()` or `chan_send()`**:
- `run_isolated_dispatch()` returns a plain sequence `{status, headers, cookies, body, session_snap}`.
- `g_sessions` stores plain `{{key, value}, ...}` association lists rather than `map` handles.

---

## 5. `ESP_DEV` vs `ESP_PROD` vs `ESP_PROD_BUNDLE`

Mode selection is **automatic** in `esp_create()`:
- Running under `eui` (normal development) defaults to **`ESP_DEV`**.
- Building with `tools/esp_build.ex` (`-D ESP_PROD_BUNDLE`) automatically switches `esp_create()` to **`ESP_PROD`** and registers every compiled route from `routes_gen.e` (`esp_get_embedded_routes()`). No `ifdef` blocks or manual `"mode"` flags are required in user `server.ex` code.
- Explicit `map:put(cfg, "mode", ESP_PROD)` remains available as an optional override (for example, pure `esp_route()` REST APIs without `.esp` templates).
- Explicit `esp_route()` calls made *after* `esp_create()` override any embedded `.esp` route for the same method and path.

| Aspect | `ESP_DEV` (default) | `ESP_PROD` (override) | `ESP_PROD_BUNDLE` (via `esp_build.ex`) |
| :--- | :--- | :--- | :--- |
| `.esp` execution | Isolated `eui` subprocess (`std/process.e`) | Not scanned at runtime (`esp_route()` only) | In-process (C-translated via `euc`) |
| Hot-reload on edit | Instant (checks `mtime` + size + hash) | Requires restart | Requires running `tools/esp_build.ex` |
| Error mapping | Maps generated `.e` errors back to `.esp` line | `try_call()` HTTP `500` + console log | `try_call()` HTTP `500` + console log |
| Static assets | Disk (`static_dir` / `esp_static`) | Disk or overlay | Embedded `"ESP1"` overlay |
| Deployment | Source files + `eui` | Binary / script + asset folders | **Single executable file** |
| Best for | Local development (instant refresh) | Pure `esp_route()` APIs | Portable single-file production deploy |

---

## 6. How the `.esp` Preprocessor Works

`include/ext/esp/compiler.e` converts each `.esp` page into a Euphoria module exporting `public procedure esp_page_<slug>()`:

- Plain HTML → `res_write("...")` escaping `\`, `"`, `\r`, `\n`, `\t`, and `\0`.
- `<% code %>` → raw Euphoria code emitted directly.
- `<%= expr %>` → `res_write_escaped(expr)` (automatic XSS protection).
- `<%== expr %>` → `res_write(expr)` (intentional raw HTML).
- `<%@ include "partials/header.esp" %>` → static preprocessing-time expansion with cycle detection using `canonical_path()` (`a -> b -> a`).
- The closing `%>` scanner skips Euphoria strings (`"..."`, `'...'`, `` `...` ``) and comments (`--`, `/* */`).
- `-- @esp:<file>:<line>` markers map generated `.e` code back to original `.esp` lines.
- **Include hoisting:** `include ...` statements inside `<% ... %>` blocks are automatically hoisted and deduplicated to the top of the generated `.e` module (while preserving line numbers with `-- hoisted:` placeholders), so `.esp` pages can directly import `std/*` or ecosystem libraries such as `ext/sqlite/sqlite.e` or `ext/esp/mdns.e`.

---

## 7. Binary Overlay Layout (`"ESP1"`)

When `tools/esp_build.ex` runs:
1. `esp_build_project()` transpiles `pages/**/*.esp` into `build_gen/` (skipping `partials/` and `_*.esp`) and emits `build_gen/routes_gen.e`.
2. `euc -D ESP_PROD_BUNDLE -i include -i build_gen -o <output> <server.ex>` compiles everything into one native executable.
3. `esp_overlay_pack()` appends all static assets to the end of that binary:

```text
+--------------------------------------------------+
| Native executable generated by euc (ELF / PE)    |
+--------------------------------------------------+  <-- overlay_start_offset
| Concatenated raw contents of public/**/*         |
+--------------------------------------------------+  <-- index_pos
| Serialized index table (little-endian):          |
|   u32 count                                      |
|   for each file:                                 |
|     u32 url_len + url_path                       |
|     u64 rel_offset                               |
|     u64 size                                     |
|     u32 mime_len + mime_type                     |
|     u32 etag_len + etag                          |
+--------------------------------------------------+  <-- EOF - 16
| Fixed 16-byte footer:                            |
|   4 bytes : "ESP1" (magic)                       |
|   8 bytes : overlay_start_offset (u64 LE)        |
|   4 bytes : index_size (u32 LE)                  |
+--------------------------------------------------+  <-- EOF
```

Operating systems ignore trailing bytes appended after ELF/PE binaries. At startup, `esp_start()` inspects the final 16 bytes of `command_line()[1]`, validates `"ESP1"` and bounds, loads the index into memory, and serves assets with zero external directories.

---

## 8. Isolation Overhead (`try_call()`) & Performance Trade-offs

Because `std/try.e:try_call()` spawns a short-lived OS thread per call to guarantee true memory isolation and `crash()` rollback, there is a deliberate trade-off:
- **Benefit:** A crashing route can never corrupt or bring down the server; all partial context/state changes roll back automatically.
- **Cost:** Creating/joining an OS thread adds ~0.99 ms per dynamic request (see [`benchmarks/RESULTS.md`](../../../benchmarks/RESULTS.md)).
- **Static assets (`200` and `304`)** bypass `try_call()` entirely and read directly from `shared_freeze()` in the worker pool, reaching **13,333 req/s** in local benchmarks.

---

## 9. Standalone mDNS / DNS-SD (`include/ext/esp/mdns.e`)

`include/ext/esp/mdns.e` (`namespace mdns`) is **100% decoupled** from `server.e`, `http.e`, and all other ESP modules. It depends only on `threaded_euphoria`'s stdlib (`std/net/socket.e`, `std/thread.e`, `std/text.e`, `std/convert.e`, `std/os.e`, `std/io.e`).

- **Thread-owned UDP socket:** `mdns_start()` spawns a dedicated OS responder thread that binds `0.0.0.0:5353` (`SO_REUSEADDR`, plus `SO_REUSEPORT` where defined), sets `IP_MULTICAST_TTL = 255` and `IP_MULTICAST_LOOP = 1`, and joins `224.0.0.251`. Creating, using, and closing the socket inside one thread keeps resource ownership simple and unambiguous.
- **Dynamic service registration:** `mdns_add_service()` updates a mutex-protected `shared_var` read live by the responder thread (avoiding `thread_create()`'s global snapshot limitation) and triggers an immediate multicast announcement covering `PTR`, `SRV`, `TXT`, and `_services._dns-sd._udp.local`.
- **Automatic LAN IPv4 detection:** When `ip = ""`, `detect_local_ipv4()` connects a temporary UDP socket to `8.8.8.8:53` (no packets sent) and reads `socket:local_address()`, falling back to `127.0.0.1` when offline.
- **Graceful goodbye:** `mdns_stop()` signals the thread, which broadcasts a `TTL = 0` goodbye packet, leaves `224.0.0.251`, closes the socket, and exits cleanly.
- **Optional real-time tracing:** `mdns_set_debug(1)` prints flushed `[mDNS]` lines to `stdout` for every announcement, query match/ignore, reply, resolve retry/hit/timeout, and goodbye.

### mDNS Debug Log Messages Reference

When `mdns_set_debug(1)` is enabled, `include/ext/esp/mdns.e` prints flushed `[mDNS] ...` lines to `stdout`:

| Message Format | Meaning |
| :--- | :--- |
| `started responder for <fqdn> -> <ip> (ttl=<n>, handle=<h>)` | Responder thread started, bound UDP `5353`, and joined multicast group `224.0.0.251`. |
| `add_service <svc> (instance=<inst>, port=<p>, txt_count=<n>)` | DNS-SD service registered via `mdns_add_service()`; triggers an immediate re-announce. |
| `announce (initial) -> 224.0.0.251:5353 <fqdn> (ttl=<n>, services=<n>, <b> bytes)` | First unsolicited multicast announcement sent automatically when the responder thread starts. |
| `announce -> 224.0.0.251:5353 <fqdn> (ttl=<n>, services=<n>, <b> bytes)` | Unsolicited multicast announcement sent after `mdns_add_service()` or `mdns_announce()`. |
| `query match from <ip>:<port> -> [<qsum>]` | Incoming mDNS query matched our hostname, a registered service (`PTR`/`SRV`/`TXT`), or `_services._dns-sd._udp.local`. |
| `query ignored from <ip>:<port> -> [<qsum>]` | Incoming mDNS query parsed successfully but did not match our hostname or registered services. |
| `reply (unicast) -> <ip>:<port> (<b> bytes)` | Reply sent directly to the requester (because the `QU` bit was set or source port `!= 5353`). |
| `reply (multicast) -> 224.0.0.251:5353 (<b> bytes)` | Reply broadcast to the mDNS multicast group so peers can cache the records. |
| `resolve query -> 224.0.0.251:5353 <fqdn> A (QU, timeout=<ms>ms)` | Initial query sent by `mdns_resolve()` from an ephemeral UDP socket with the `QU` flag. |
| `resolve retry -> 224.0.0.251:5353 <fqdn> A (QU)` | Retry sent every `500 ms` by `mdns_resolve()` while still waiting before the deadline. |
| `resolve hit from <ip>:<port> -> <fqdn> = <ip>` | Valid non-goodbye (`TTL > 0`) `A` record received matching the requested `.local` hostname. |
| `resolve timeout for <fqdn> (<ms>ms)` | No matching `A` record arrived before `timeout_ms`; `mdns_resolve()` returns `""`. |
| `goodbye -> 224.0.0.251:5353 <fqdn> (ttl=0, services=<n>, <b> bytes)` | Shutdown packet sent with `TTL = 0` so peers evict cached records immediately. |
| `stopped responder for <fqdn>` | Responder thread left `224.0.0.251`, closed its UDP socket, and exited cleanly. |

In `<qsum>`, each question is formatted as `<qname> <qtype>` (e.g. `A`, `PTR`, `TXT`, `SRV`, `ANY`, or `TYPE<num>`), with `(QU)` appended when the unicast-response bit (`0x8000`) is set.
- **Resolver (`mdns_resolve`):** Uses an ephemeral UDP socket with the `QU` (unicast-response) bit so it works cleanly even when port `5353` is already bound by a local mDNS daemon.
