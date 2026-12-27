# Implementation Roadmap — `eu-web` (Euphoria Web Pages) v1

Incremental, independently testable implementation blocks for **eu-web v1** (Linux & Windows).

> **Cross-cutting rules (see [AGENTS.md](AGENTS.md)):**
> - Toolchain: `threaded_euphoria` `v4.2.0-threaded.8` (`6fb90b1`) on `PATH` and under `/home/doug/threadEU/source/build-linux-x64/`.
> - Single direct public API (no 2-layer pattern).
> - Functions may be called discarding their return value directly (no `{} = func(...)` or `_ = func(...)`).
> - Dependencies restricted to the `threaded_euphoria` stdlib (`std/thread.e`, `std/try.e`, `std/net/socket.e`, etc.).
> - Linux and Windows portability (path separators, sockets, line endings).

---

## Block Dependency Graph

```mermaid
flowchart TD
    B0["Block 0: Foundations & Layout"] --> B1["Block 1: HTTP Context & Utils (web/http.e)"]
    B0 --> B2["Block 2: .eup Preprocessor (web/compiler.e)"]
    B0 --> B3["Block 3: Binary Overlay WEB1 (web/overlay.e)"]
    B1 --> B4["Block 4: multipart/form-data Parser (web/multipart.e)"]
    B1 --> B5["Block 5: HTTP/1.1 Server & WEB_PROD (web/server.e)"]
    B3 --> B5
    B4 --> B5
    B2 --> B6["Block 6: WEB_DEV Hot-Reload Mode"]
    B5 --> B6
    B2 --> B7["Block 7: Build CLI (tools/web_build.ex)"]
    B3 --> B7
    B5 --> B7
    B6 --> B8["Block 8: Demo App (demo/)"]
    B7 --> B8
    B8 --> B9["Block 9: End-to-End Validation & Docs"]
    B9 --> B10["Block 10: Edge-Case Suite & Benchmarks"]
```

---

## Block 0 — Foundations & Repository Layout
**Status:** `[x]` Done

- [x] `AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, `.gitignore`, `eu.cfg`, `LICENSE`, `README.md`
- [x] Git `master` connected to `https://github.com/xfox26/eu-web`
- [x] Directory skeleton: `web/`, `tools/`, `tests/`, `demo/ext/web/simple-server/pages/partials/`, `demo/ext/web/simple-server/public/css/`

---

## Block 1 — HTTP Context, Response, Session, App & Utilities (`web/http.e`)
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] Utilities: `html_escape`, `url_encode`, `url_decode`, `web_safe_filename`
- [x] Per-thread/request isolated context (`web_ctx_reset`, `web_ctx_set_request`, etc.)
- [x] Request API: `req_method`, `req_path`, `req_query`, `req_form`, `req_param`, `req_header`, `req_cookie`, `req_body`, `req_ip`
- [x] Upload API: `req_has_file`, `req_file`, `req_files`, `req_file_bytes`, `req_file_save`
- [x] Response API: `res_write`, `res_write_escaped`, `res_writeln`, `res_status`, `res_header`, `res_cookie`, `res_redirect`, `res_json`, `res_clear`, `res_end`
- [x] Session & App API: `session_get`, `session_set`, `session_destroy`, `app_get`, `app_set`, `app_inc` (atomic via `shared_add()`)
- [x] Verified via `tests/test_http.ex` (80 assertions, 8-thread `app_inc`, `eutest` + `euc`)

---

## Block 2 — `.eup` Preprocessor & Route Generator (`web/compiler.e`)
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] Tags: `<% code %>`, `<%= expr %>` (XSS-escaped), `<%== expr %>` (raw), `<%@ include "rel/path.eup" %>` (cycle detection)
- [x] HTML literal escaping (`\`, `"`, `\r`, `\n`, `\t`, `\0`) and `-- @eup:<file>:<line>` markers
- [x] String/comment-aware `%>` scanner inside Euphoria code tags
- [x] `web_transpile_source`, `web_transpile_file`, `web_get_includes`, `web_build_project` (generating `routes_gen.e` with `web_get_embedded_routes()`)
- [x] Verified via `tests/test_compiler.ex` (`eutest` + `euc` + subprocess runtime execution)

---

## Block 3 — `"WEB1"` Binary Overlay (`web/overlay.e`)
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] Exact little-endian format: concatenated raw assets + index table (`url_path`, `offset`, `size`, `mime_type`, `etag`) + 16-byte footer (`"WEB1"` + `u64 LE offset` + `u32 LE index_size`)
- [x] MIME detection and deterministic `ETag` computation
- [x] Lock-free `shared_freeze()` cache for small assets and on-demand `seek` reads for large assets
- [x] Verified via `tests/test_overlay.ex` (bytes `0..255`, `shared_freeze()` vs `seek`, empty `public/`, corrupt footer)

---

## Block 4 — Safe `multipart/form-data` Parser (`web/multipart.e`)
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] `web_extract_boundary`, `web_parse_multipart`, `web_multipart_cleanup_paths`
- [x] Text fields, binary payloads (`\0..255`), multiple files per field, empty `filename=""` handling
- [x] `web_safe_filename()` sanitization, `max_upload_bytes` enforcement with zero orphan temp files
- [x] Verified via `tests/test_multipart.ex` (`eutest` + `euc`)

---

## Block 5 — Multi-Thread HTTP/1.1 Server & `WEB_PROD` (`web/server.e`)
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] `WEB_DEV = 1`, `WEB_PROD = 2`, `web_create`, `web_route` (`"*"` + `:param`), `web_static`, `web_use`, `web_start`, `web_stop`
- [x] HTTP/1.1 parser/serializer, `Content-Length`, `form-urlencoded`, `multipart/form-data`, `HEAD`, `Set-Cookie`
- [x] Static serving: `"WEB1"` overlay first, then disk mounts with traversal protection, MIME, `ETag`, and `304 Not Modified`
- [x] `WEB_PROD`: `accept()` loop → buffered channel (`chan_create`) → OS worker pool (`std/thread.e`) → `try_call()` crash isolation (`THREAD_CRASH_ISOLATE`)
- [x] Verified via `tests/test_server.ex` (`eutest` + `euc`)

---

## Block 6 — `WEB_DEV` Hot-Reload Mode
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] Tracks `mtime`, size, and content hash of `.eup` pages and transitive `<%@ include %>` files
- [x] Re-transpiles into `.eup_cache/` on demand when changed
- [x] Isolated `eui` subprocess runner returning response, session, and app sync via `stdout` (`__WEB_DEV_RES__:`)
- [x] Compile/runtime errors returned as HTTP `500` without crashing the server
- [x] Verified via `tests/test_server.ex` (`eutest` + `euc`)

---

## Block 7 — Single-Executable Build CLI (`tools/web_build.ex`)
**Status:** `[x]` Done

- [x] CLI options: `--app`, `--server`, `--pages`, `--public`, `--gen`, `-o/--out`, `--euc`, `-h/--help`
- [x] Pipeline: `web_build_project` → `euc -D WEB_PROD_BUNDLE` → `web_overlay_pack` + `"WEB1"` verification
- [x] Tested on `demo/` (`tmp/demo_web`, 952,934 bytes, 1 overlay asset, `"WEB1"` footer verified)

---

## Block 8 — Demo Application (`demo/`)
**Status:** `[x]` Done

- [x] `demo/ext/web/simple-server/server.ex` (zero-`ifdef`, automatic `WEB_DEV`/`WEB_PROD` via `web_create()`)
- [x] `demo/ext/web/simple-server/pages/partials/header.eup` & `footer.eup`
- [x] `demo/ext/web/simple-server/pages/index.eup` (XSS-escaped `?name=`, atomic `app_inc`, session)
- [x] `demo/ext/web/simple-server/pages/upload.eup` (multipart upload to `./uploads/` via `web_safe_filename`)
- [x] `demo/ext/web/simple-server/pages/crash_test.eup` (`/crash` → HTTP `500` isolation test)
- [x] `demo/ext/web/simple-server/public/css/style.css`

---

## Block 9 — End-to-End Validation & Documentation
**Status:** `[x]` Done (100% PASS + docs complete)

- [x] Unit test suite (`eutest`): 5/5 files passing (`100% success`)
- [x] `WEB_DEV` integration: `GET /`, XSS escape, `POST /upload`, `/css/style.css` (`ETag`), live hot-reload verified without restart
- [x] Isolated `WEB_PROD_BUNDLE` binary (`/tmp/web_isolated_test`, no `pages/` or `public/`): 20/20 parallel `GET /` (`visits=21`), overlay CSS `200` + `If-None-Match` `304`, `POST /upload` saved to `./uploads/`, `GET /crash` `500` → `GET /` `200` (`visits=22`)
- [x] Ecosystem-standard `--**` docstrings (`include/ext/web/*.e`), `docs/ext/web/API.md` (77 routines, 4 constants), `docs/ext/web/README.md`, `docs/ext/web/ARCHITECTURE.md` (English), and `README.md`
- [x] Legacy prompt document removed and temp directories cleaned

---

## Block 10 — Edge-Case Suite & Benchmarks
**Status:** `[x]` Done (`tests/test_edge_cases.ex` + `benchmarks/bench_web.ex` + `benchmarks/RESULTS.md`)

- [x] HTTP/1.1 & security edge cases (`400`/`413`/`431`, colon headers, `%00`/`%5c` traversal, query edge cases)
- [x] Compiler edge cases (empty, HTML-only, code-only, `%>` in comments/strings, 1-node & 3-node cycles)
- [x] Multipart & overlay edge cases (`0`-byte files, `../../`, crash upload cleanup, 12-thread storm w/ 60 uploads, corrupt overlay)
- [x] Real bug fixed with regression test: `res_json(1)` colliding with `std/map.e` internal table slot `1` (`g_last_internal_map` guard in `web/http.e`)
- [x] Micro-benchmarks and `WEB_PROD` HTTP/1.1 throughput/scaling benchmarks reported in [benchmarks/RESULTS.md](benchmarks/RESULTS.md)
