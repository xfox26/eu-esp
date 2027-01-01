# eu-web — API Reference

> Auto-generated from `--**` docstrings in `include/ext/web/` by `gen_ext_docs.py`.

## Modules

| Module | Summary | Exports |
| :--- | :--- | :--- |
| [`compiler.e`](#compilere) | `.eup` to `.e` template preprocessor and `routes_gen.e` generator. | 6 routines, 15 constants |
| [`http.e`](#httpe) | Per-request/thread HTTP context API (`req_*`, `res_*`, `session_*`, `app_*`, | 49 routines, 0 constants |
| [`mdns.e`](#mdnse) | Standalone mDNS (RFC 6762) and DNS-SD (RFC 6763) responder and resolver. | 10 routines, 0 constants |
| [`multipart.e`](#multiparte) | Safe `multipart/form-data` parser with configurable `max_upload_bytes`, | 3 routines, 0 constants |
| [`overlay.e`](#overlaye) | Binary overlay (`"WEB1"`) packager and runtime reader for single-executable | 13 routines, 2 constants |
| [`server.e`](#servere) | Multi-thread HTTP/1.1 server with routing, middleware, static `ETag`/`304`, | 7 routines, 2 constants |

## `compiler.e`

`.eup` to `.e` template preprocessor and `routes_gen.e` generator.

Supported tags:
- `<% code %>` — raw Euphoria code emitted directly
- `<%= expr %>` — escaped HTML output via `res_write_escaped(expr)`
- `<%== expr %>` — raw unescaped output via `res_write(expr)`
- `<%@ include "relative/path.eup" %>` — static include with cycle detection

### Constants

| Name | Value | Description |
| :--- | :--- | :--- |
| `EUP_TAG_CODE` | `1` | `<% code %>` |
| `EUP_TAG_EXPR_ESCAPED` | `2` | `<%= expr %>` |
| `EUP_TAG_EXPR_RAW` | `3` | `<%== expr %>` |
| `EUP_TAG_DIRECTIVE` | `4` | `<%@ directive %>` |
| `EUP_TOK_KIND` | `1` | one of `EUP_TAG_*` |
| `EUP_TOK_OPEN_POS` | `2` | 1-based byte offset of `<` in `<%` |
| `EUP_TOK_BODY_START` | `3` | 1-based byte offset of first char inside body |
| `EUP_TOK_BODY_END` | `4` | 1-based byte offset of last char inside body (may be < BODY_START if empty) |
| `EUP_TOK_CLOSE_POS` | `5` | 1-based byte offset of `%` in `%>` |
| `EUP_TOK_START_LINE` | `6` | 1-based line of `BODY_START` |
| `EUP_TOK_START_COL` | `7` | 1-based column of `BODY_START` |
| `EUP_TOK_END_LINE` | `8` | 1-based line of position immediately after `BODY_END` |
| `EUP_TOK_END_COL` | `9` | 1-based column of position immediately after `BODY_END` |
| `EUP_TOK_INNER` | `10` | raw body slice `raw[BODY_START .. BODY_END]` |
| `EUP_TOK_EXTRA` | `11` | `{}` for code/expr; `{ok, path_or_err, path_start, path_end}` for `EUP_TAG_DIRECTIVE` |

### Routines

#### `web_tokenize_eup`

```euphoria
public function web_tokenize_eup(sequence raw, sequence display_file = "<memory>")
```

Tokenize `.eup` template source into exact tag spans without performing disk I/O.

Reuses `find_tag_end()`, which skips Euphoria string literals (`"..."`, `'...'`, `` `...` ``)
and comments (`--`, `/* */`) for code/expression tags, and literal `%>` for directive tags.

Line and column coordinates are 1-based; `\n` increments the line and resets column to 1,
while `\r` is ignored so LF and CRLF inputs produce identical column coordinates.

Returns `{1, tokens, ""}` on success, or `{0, tokens_so_far, error_msg}` on unclosed tag.

#### `web_compiler_last_error`

```euphoria
public function web_compiler_last_error()
```

Return the last error message recorded by the compiler.

#### `web_transpile_source`

```euphoria
public function web_transpile_source(sequence eup_path)
```

Transpile an `.eup` file to Euphoria body code and collect transitive includes.
Returns `{1, body_code, includes}` on success, or `{0, error_msg, includes}` on failure.

#### `web_transpile_file`

```euphoria
public function web_transpile_file(sequence eup_path, sequence out_e_path, sequence proc_name = "")
```

Transpile a single `.eup` file into a standalone `.e` module at `out_e_path`.
Wraps the generated code in a `public procedure web_page_<slug>()` function
(or uses `proc_name` if specified). Returns `1` on success, `0` on failure.

#### `web_get_includes`

```euphoria
public function web_get_includes(sequence eup_path)
```

Return the list of transitive `<%@ include %>` file paths referenced by `eup_path`.
Returns `{}` if there are no includes or if parsing fails (check `web_compiler_last_error()`).

#### `web_build_project`

```euphoria
public function web_build_project(sequence pages_dir, sequence out_dir)
```

Transpile all non-partial `.eup` pages under `pages_dir` into `out_dir` and
generate `out_dir/routes_gen.e` exporting `web_get_embedded_routes()`
(automatically loaded and registered by `web_create()` under `-D WEB_PROD_BUNDLE`).
Returns `1` on success, `0` on failure.

## `http.e`

Per-request/thread HTTP context API (`req_*`, `res_*`, `session_*`, `app_*`,
uploads, and `html_escape` / `url_encode` / `url_decode` / `web_safe_filename`).

In `WEB_PROD`, each worker thread inherits its own isolated snapshot of all
module-level request/response variables when spawned by `thread_create()`,
so per-request context requires zero locking. Application and session
stores use shared handles (`syncmap:new`, `shared_create`, `mutex_create`)
initialized on the main thread before workers start.

### Routines

#### `html_escape`

```euphoria
public function html_escape(object s)
```

Escape HTML special characters (`&`, `<`, `>`, `"`, `'`) to prevent XSS.

#### `url_encode`

```euphoria
public function url_encode(sequence s)
```

Percent-encode a string according to RFC 3986.

#### `url_decode`

```euphoria
public function url_decode(sequence s)
```

Decode a percent-encoded URL string (`+` becomes space, `%XX` becomes byte).
Invalid `%` sequences are preserved literally.

#### `web_safe_filename`

```euphoria
public function web_safe_filename(sequence raw_name)
```

Sanitize an uploaded filename, stripping path traversal (`../`), directory
separators (`/` and `\`), control/forbidden characters, and Windows reserved names.
Returns `""` if no safe filename remains.

#### `web_ctx_reset`

```euphoria
public procedure web_ctx_reset()
```

Ensure a fresh, empty request/response context for the current thread.

#### `web_ctx_set_request`

```euphoria
public procedure web_ctx_set_request(map:map req)
```

Populate the active request context from a map.
Recognized keys: `"method"`, `"path"`, `"query"`, `"form"`, `"params"`,
`"headers"`, `"cookies"`, `"body"`, `"ip"`, `"uploads"`.

#### `web_ctx_set_route_params`

```euphoria
public procedure web_ctx_set_route_params(map:map params)
```

Set route parameters extracted by the router.

#### `web_ctx_set_uploads`

```euphoria
public procedure web_ctx_set_uploads(map:map files_map)
```

Set parsed uploaded files map (`field -> sequence of file_info maps`).

#### `web_ctx_set_session_id`

```euphoria
public procedure web_ctx_set_session_id(sequence sid)
```

Explicitly set the active session ID (used by `WEB_DEV` runner or tests).

#### `web_ctx_get_session_id`

```euphoria
public function web_ctx_get_session_id()
```

Return the current session ID (`""` if no session has been started yet).

#### `web_ctx_is_ended`

```euphoria
public function web_ctx_is_ended()
```

Return `1` if `res_end()` has been called for the active request.

#### `web_ctx_get_saved_uploads`

```euphoria
public function web_ctx_get_saved_uploads()
```

Return the list of temporary upload paths already saved via `req_file_save()`.

#### `web_ctx_get_uploads_to_cleanup`

```euphoria
public function web_ctx_get_uploads_to_cleanup()
```

Return all temporary upload paths that have not been moved via `req_file_save()`.

#### `web_ctx_cleanup_uploads`

```euphoria
public procedure web_ctx_cleanup_uploads()
```

Delete all temporary uploaded files that were not saved with `req_file_save()`.

#### `web_ctx_get_response`

```euphoria
public function web_ctx_get_response()
```

Snapshot the current response state as a map containing:
`"status"`, `"headers"` (list of `{name, value}`), `"cookies"` (list of strings),
`"body"`, `"ended"`, and `"session_id"`.

#### `req_method`

```euphoria
public function req_method()
```

Return the HTTP method of the current request (e.g. `"GET"`, `"POST"`).

#### `req_path`

```euphoria
public function req_path()
```

Return the decoded path of the current request (without query string).

#### `req_query`

```euphoria
public function req_query(sequence name, object def = "")
```

Return a query string parameter by name, or `def` if missing.

#### `req_form`

```euphoria
public function req_form(sequence name, object def = "")
```

Return a POST form field by name, or `def` if missing.

#### `req_param`

```euphoria
public function req_param(sequence name, object def = "")
```

Return a parameter checking route params first, then query string, then form body.

#### `req_header`

```euphoria
public function req_header(sequence name, object def = "")
```

Return a request header value (case-insensitive), or `def` if missing.

#### `req_cookie`

```euphoria
public function req_cookie(sequence name, object def = "")
```

Return a request cookie value by name, or `def` if missing.

#### `req_body`

```euphoria
public function req_body()
```

Return the raw request body bytes/string.

#### `req_ip`

```euphoria
public function req_ip()
```

Return the remote client IP address.

#### `req_has_file`

```euphoria
public function req_has_file(sequence field)
```

Return `1` if at least one file was uploaded under `field`, else `0`.

#### `req_files`

```euphoria
public function req_files(sequence field)
```

Return all uploaded file info maps for `field` (or `{}` if none).

#### `req_file`

```euphoria
public function req_file(sequence field)
```

Return the first uploaded file info map for `field` containing
`"filename"`, `"content_type"`, `"size"`, and `"tmp_path"`, or `0` if absent.

#### `req_file_bytes`

```euphoria
public function req_file_bytes(object file_info)
```

Read the raw binary bytes of an uploaded file from its `"tmp_path"`.

#### `req_file_save`

```euphoria
public function req_file_save(object file_info, sequence dest_path)
```

Move an uploaded temporary file to `dest_path`, creating parent directories
if needed, and mark it saved so automatic cleanup will not remove it.
Returns `1` on success, `0` on failure.

#### `res_write`

```euphoria
public procedure res_write(object data)
```

Append raw data (text, bytes, or converted value) to the response body.

#### `res_write_escaped`

```euphoria
public procedure res_write_escaped(object data)
```

Convert `data` to string, HTML-escape it, and append to the response body.

#### `res_writeln`

```euphoria
public procedure res_writeln(object data)
```

Append data followed by `\n` to the response body.

#### `res_status`

```euphoria
public procedure res_status(integer code)
```

Set the HTTP response status code (e.g. `200`, `404`, `500`).

#### `res_header`

```euphoria
public procedure res_header(sequence name, sequence value)
```

Set a response header (replaces any previous header with the same name, case-insensitive).

#### `res_cookie`

```euphoria
public procedure res_cookie(sequence name, sequence val, object opts = 0)
```

Append a `Set-Cookie` header.
Optional `opts` map keys: `"path"`, `"domain"`, `"max_age"`, `"expires"`,
`"http_only"`, `"secure"`, `"same_site"`.

#### `res_redirect`

```euphoria
public procedure res_redirect(sequence url, integer code = 302)
```

Respond with an HTTP redirect to `url` (default `302`) and end the response.

#### `res_json`

```euphoria
public procedure res_json(object data, integer code = 200)
```

Respond with JSON content and HTTP status `code` (default `200`).
Accepts a raw JSON string (`{...}`, `[...]`, `true`, `false`, `null`),
a plain string (JSON-quoted), a sequence (JSON array), or a `std/map` (JSON object).

#### `res_clear`

```euphoria
public procedure res_clear()
```

Clear the buffered response body.

#### `res_end`

```euphoria
public procedure res_end()
```

Mark the response as finished so subsequent writes are ignored.

#### `session_get`

```euphoria
public function session_get(object key, object def = 0)
```

Retrieve a value from the current client session, or `def` if missing.

#### `session_set`

```euphoria
public procedure session_set(object key, object val)
```

Store a value in the current client session, creating a session ID cookie if needed.

#### `session_destroy`

```euphoria
public procedure session_destroy()
```

Destroy the current client session and expire its `WEB_SID` cookie.

#### `app_get`

```euphoria
public function app_get(object key, object def = 0)
```

Retrieve an application-wide shared value, or `def` if missing.

#### `app_set`

```euphoria
public procedure app_set(object key, object val)
```

Store an application-wide shared value visible to all worker threads.

#### `app_inc`

```euphoria
public function app_inc(object key, atom delta = 1)
```

Atomically increment an application-wide numeric counter by `delta` (default `1`)
using `std/thread.e:shared_add()` and return the updated value.

#### `web_session_export_current`

```euphoria
public function web_session_export_current()
```

Export the active session snapshot (`{sid, dirty, destroyed, pairs}`).

#### `web_session_apply`

```euphoria
public procedure web_session_apply(sequence sid, integer destroyed, sequence pairs)
```

Apply a session snapshot returned by an `WEB_DEV` subprocess.

#### `web_app_export_all`

```euphoria
public function web_app_export_all()
```

Export all application-wide keys and values as `{ {key, val}, ... }`.

#### `web_app_apply_all`

```euphoria
public procedure web_app_apply_all(sequence pairs)
```

Merge `{ {key, val}, ... }` into the application store (used by `WEB_DEV`).

## `mdns.e`

Standalone mDNS (RFC 6762) and DNS-SD (RFC 6763) responder and resolver.

Pure Euphoria implementation built strictly on `std/net/socket.e` and
`std/thread.e`. Zero coupling with `ext/web/server.e`, `ext/web/http.e`,
or any other eu-web module.

### Routines

#### `mdns_start`

```euphoria
public function mdns_start(sequence hostname, sequence ip = "", integer ttl = DEFAULT_TTL)
```

Start a dedicated mDNS responder thread for `<hostname>.local`.

Parameters:
  * `hostname` - host label or FQDN (e.g. `"myapp"` or `"myapp.local"`), normalized to lowercase + `.local`
  * `ip`       - optional IPv4 address (`""` auto-detects the primary LAN interface)
  * `ttl`      - record TTL in seconds (default `120`)

Returns:
  Positive integer handle on success, or `0` on failure (check `mdns_last_error()`).

#### `mdns_add_service`

```euphoria
public function mdns_add_service(integer handle, sequence service_type, integer port, sequence txt_records = {})
```

Register a DNS-SD service on an active mDNS responder and trigger an announcement.

Example: `mdns_add_service(h, "_http._tcp", 8080, {"path=/"})`
Returns `1` on success, `0` on failure (check `mdns_last_error()`).

#### `mdns_announce`

```euphoria
public procedure mdns_announce(integer handle)
```

Trigger an immediate unsolicited multicast announcement (useful after network change or wake).

#### `mdns_get_hostname`

```euphoria
public function mdns_get_hostname(integer handle)
```

Return the normalized hostname (e.g. `"myapp.local"`), or `""` for an invalid handle.

#### `mdns_get_ip`

```euphoria
public function mdns_get_ip(integer handle)
```

Return the announced IPv4 address (e.g. `"192.168.1.42"`), or `""` for an invalid handle.

#### `mdns_is_running`

```euphoria
public function mdns_is_running(integer handle)
```

Return `1` if the responder thread is currently running, `0` otherwise.

#### `mdns_set_debug`

```euphoria
public procedure mdns_set_debug(integer enabled)
```

Enable (`1`) or disable (`0`) verbose `[mDNS]` debug logging to stdout.

#### `mdns_last_error`

```euphoria
public function mdns_last_error()
```

Return the last error message recorded by `mdns`.

#### `mdns_stop`

```euphoria
public procedure mdns_stop(integer handle)
```

Send a goodbye packet (`TTL = 0`), stop the responder thread cleanly, and close its UDP socket.

#### `mdns_resolve`

```euphoria
public function mdns_resolve(sequence hostname, integer timeout_ms = DEFAULT_TIMEOUT_MS)
```

Resolve `<hostname>.local` via mDNS (`224.0.0.251:5353`).
Returns the IPv4 address string on success, or `""` on timeout/error.

## `multipart.e`

Safe `multipart/form-data` parser with configurable `max_upload_bytes`,
filename sanitization via `web_safe_filename()`, collision-free temp file
creation in `upload_tmp_dir`, and cleanup helpers.

### Routines

#### `web_multipart_cleanup_paths`

```euphoria
public procedure web_multipart_cleanup_paths(sequence paths)
```

Delete all temporary file paths in `paths` that still exist on disk.

#### `web_extract_boundary`

```euphoria
public function web_extract_boundary(sequence content_type)
```

Extract the `boundary` parameter from a `multipart/form-data` `Content-Type` header.
Returns `""` if missing or not multipart.

#### `web_parse_multipart`

```euphoria
public function web_parse_multipart(sequence content_type, sequence raw_body, atom max_upload_bytes = DEFAULT_MAX_UPLOAD_BYTES, sequence upload_tmp_dir = "./tmp/uploads")
```

Parse a `multipart/form-data` request body safely.
Uploaded files are written to `upload_tmp_dir` with sanitized filenames and
checked against `max_upload_bytes` (default 10 MiB). On error or limit
overflow, any temporary files created during parsing are removed automatically.

Returns a `map` with keys: `"ok"`, `"error"`, `"form"`, `"files"`, `"tmp_paths"`.

## `overlay.e`

Binary overlay (`"WEB1"`) packager and runtime reader for single-executable
static assets with lock-free `shared_freeze()` caching and `seek` fallback.

Overlay layout at EOF:
1. Concatenated raw contents of all files in `public/`
2. Serialized little-endian index table (`url_path`, `offset`, `size`, `mime_type`, `etag`)
3. Fixed 16-byte footer: `"WEB1"` + `u64 LE overlay_start_offset` + `u32 LE index_size`

### Constants

| Name | Value | Description |
| :--- | :--- | :--- |
| `WEB_OVERLAY_MAGIC` | `"WEB1"` | Binary magic signature stored in the final 16-byte overlay footer. |
| `WEB_OVERLAY_FOOTER_SIZE` | `16` | Fixed byte size of the overlay footer (`4` magic + `8` offset + `4` index size). |

### Routines

#### `web_overlay_last_error`

```euphoria
public function web_overlay_last_error()
```

Return the last overlay error message.

#### `web_overlay_set_freeze_threshold`

```euphoria
public procedure web_overlay_set_freeze_threshold(atom max_bytes)
```

Set the maximum file size (in bytes) eligible for `shared_freeze()` caching.

#### `web_mime_type`

```euphoria
public function web_mime_type(sequence path)
```

Determine MIME type from a file path or URL extension.

#### `web_compute_etag`

```euphoria
public function web_compute_etag(sequence bytes)
```

Compute a deterministic quoted HTTP `ETag` for raw file bytes.

#### `web_overlay_pack`

```euphoria
public function web_overlay_pack(sequence exe_path, sequence public_dir)
```

Append all files inside `public_dir` plus index and 16-byte `"WEB1"` footer
to the end of `exe_path`. Returns `1` on success, `0` on failure.

#### `web_overlay_has`

```euphoria
public function web_overlay_has(sequence exe_path = "")
```

Return `1` if `exe_path` contains a structurally valid `"WEB1"` footer.

#### `web_overlay_unload`

```euphoria
public procedure web_overlay_unload()
```

Unload any currently loaded overlay and release its `shared_freeze()` handles.

#### `web_overlay_load`

```euphoria
public function web_overlay_load(sequence exe_path = "")
```

Load the `"WEB1"` overlay table from `exe_path` (defaults to `command_line()[1]`).
Files at or below the freeze threshold are stored in `shared_freeze()` for
lock-free reads across all worker threads; larger files are read via `seek`.
Returns `1` on success, `0` if absent or corrupt (check `web_overlay_last_error()`).

#### `web_overlay_is_loaded`

```euphoria
public function web_overlay_is_loaded()
```

Return `1` if an `"WEB1"` overlay is currently loaded.

#### `web_overlay_count`

```euphoria
public function web_overlay_count()
```

Return the number of assets registered in the loaded overlay.

#### `web_overlay_list`

```euphoria
public function web_overlay_list()
```

Return a list of all asset URL paths stored in the loaded overlay.

#### `web_overlay_get_meta`

```euphoria
public function web_overlay_get_meta(sequence url_path)
```

Look up metadata for `url_path` in the loaded overlay.
Returns a `map` with `"url_path"`, `"size"`, `"mime_type"`, `"etag"`, `"frozen"`,
or `0` if not found.

#### `web_overlay_read`

```euphoria
public function web_overlay_read(sequence url_path)
```

Retrieve an asset's metadata and raw bytes from the loaded overlay.
Returns a `map` with `"url_path"`, `"size"`, `"mime_type"`, `"etag"`, `"frozen"`,
and `"bytes"`, or `0` if not found or unreadable.

## `server.e`

Multi-thread HTTP/1.1 server with routing, middleware, static `ETag`/`304`,
`"WEB1"` overlay loading, graceful shutdown, `WEB_DEV` hot-reload, and
`WEB_PROD` native OS worker pool with `try_call()` crash isolation.

### Constants

| Name | Value | Description |
| :--- | :--- | :--- |
| `WEB_DEV` | `1` | Development mode: hot-reload `.eup` pages via isolated `eui` subprocess. |
| `WEB_PROD` | `2` | Production mode: in-process native OS worker pool with `try_call()` crash isolation. |

### Routines

#### `web_create`

```euphoria
public function web_create(map:map config)
```

Create a new eu-web server instance configured by `config` (`std/map`).
Supported keys: `"host"` (`"127.0.0.1"`), `"port"` (`8080`), `"workers"`
(`0` = `thread_cpu_count()`), `"mode"` (optional override: defaults automatically
to `WEB_PROD` when compiled with `-D WEB_PROD_BUNDLE` and `WEB_DEV` otherwise),
`"pages_dir"`, `"static_dir"`, `"max_body_bytes"`, `"max_upload_bytes"`
(10 MiB), `"upload_tmp_dir"` (`"./tmp/uploads"`), `"cache_dir"` (`".eup_cache"`),
`"eui_path"`.

When built with `tools/web_build.ex` (`-D WEB_PROD_BUNDLE`), `web_create()`
automatically registers all compiled `.eup` routes from `routes_gen.e` so user
code requires no `ifdef` blocks; explicit `web_route()` calls made afterwards
override any embedded page.

#### `web_route`

```euphoria
public procedure web_route(integer srv, sequence method, sequence path, integer handler_rid)
```

Register a route handler (`routine_id` of a 0-arg procedure) for `method`
(e.g. `"GET"`, `"POST"`, or `"*"`) and `path` (supports `:param` segments).

#### `web_static`

```euphoria
public procedure web_static(integer srv, sequence url_prefix, sequence dir_path)
```

Mount a static directory at `url_prefix` (e.g. `"/css"` -> `"./public/css"`).

#### `web_use`

```euphoria
public procedure web_use(integer srv, integer middleware_rid)
```

Register a middleware (`routine_id` of a 0-arg procedure) executed before handlers.

#### `web_stop`

```euphoria
public procedure web_stop(integer srv)
```

Signal a running server to perform a graceful shutdown.

#### `web_server_is_running`

```euphoria
public function web_server_is_running(integer srv)
```

Return `1` if the server is currently bound and accepting connections.

#### `web_start`

```euphoria
public procedure web_start(integer srv)
```

Start the HTTP/1.1 accept loop and worker pool. Blocks until `web_stop(srv)`.
