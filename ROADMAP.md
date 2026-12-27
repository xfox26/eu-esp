# Implementation Roadmap — `eu-esp` (Euphoria Server Pages) v1

Incremental, independently testable implementation blocks for **ESP v1** (Linux & Windows).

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
    B0["Block 0: Foundations & Layout"] --> B1["Block 1: HTTP Context & Utils (esp/http.e)"]
    B0 --> B2["Block 2: .esp Preprocessor (esp/compiler.e)"]
    B0 --> B3["Block 3: Binary Overlay ESP1 (esp/overlay.e)"]
    B1 --> B4["Block 4: multipart/form-data Parser (esp/multipart.e)"]
    B1 --> B5["Block 5: HTTP/1.1 Server & ESP_PROD (esp/server.e)"]
    B3 --> B5
    B4 --> B5
    B2 --> B6["Block 6: ESP_DEV Hot-Reload Mode"]
    B5 --> B6
    B2 --> B7["Block 7: Build CLI (tools/esp_build.ex)"]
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
- [x] Git `master` connected to `https://github.com/xfox26/eu-esp`
- [x] Directory skeleton: `esp/`, `tools/`, `tests/`, `demo/ext/esp/simple-server/pages/partials/`, `demo/ext/esp/simple-server/public/css/`

---

## Block 1 — HTTP Context, Response, Session, App & Utilities (`esp/http.e`)
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] Utilities: `html_escape`, `url_encode`, `url_decode`, `esp_safe_filename`
- [x] Per-thread/request isolated context (`esp_ctx_reset`, `esp_ctx_set_request`, etc.)
- [x] Request API: `req_method`, `req_path`, `req_query`, `req_form`, `req_param`, `req_header`, `req_cookie`, `req_body`, `req_ip`
- [x] Upload API: `req_has_file`, `req_file`, `req_files`, `req_file_bytes`, `req_file_save`
- [x] Response API: `res_write`, `res_write_escaped`, `res_writeln`, `res_status`, `res_header`, `res_cookie`, `res_redirect`, `res_json`, `res_clear`, `res_end`
- [x] Session & App API: `session_get`, `session_set`, `session_destroy`, `app_get`, `app_set`, `app_inc` (atomic via `shared_add()`)
- [x] Verified via `tests/test_http.ex` (80 assertions, 8-thread `app_inc`, `eutest` + `euc`)

---

## Block 2 — `.esp` Preprocessor & Route Generator (`esp/compiler.e`)
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] Tags: `<% code %>`, `<%= expr %>` (XSS-escaped), `<%== expr %>` (raw), `<%@ include "rel/path.esp" %>` (cycle detection)
- [x] HTML literal escaping (`\`, `"`, `\r`, `\n`, `\t`, `\0`) and `-- @esp:<file>:<line>` markers
- [x] String/comment-aware `%>` scanner inside Euphoria code tags
- [x] `esp_transpile_source`, `esp_transpile_file`, `esp_get_includes`, `esp_build_project` (generating `routes_gen.e` with `esp_get_embedded_routes()`)
- [x] Verified via `tests/test_compiler.ex` (`eutest` + `euc` + subprocess runtime execution)

---

## Block 3 — `"ESP1"` Binary Overlay (`esp/overlay.e`)
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] Exact little-endian format: concatenated raw assets + index table (`url_path`, `offset`, `size`, `mime_type`, `etag`) + 16-byte footer (`"ESP1"` + `u64 LE offset` + `u32 LE index_size`)
- [x] MIME detection and deterministic `ETag` computation
- [x] Lock-free `shared_freeze()` cache for small assets and on-demand `seek` reads for large assets
- [x] Verified via `tests/test_overlay.ex` (bytes `0..255`, `shared_freeze()` vs `seek`, empty `public/`, corrupt footer)

---

## Block 4 — Safe `multipart/form-data` Parser (`esp/multipart.e`)
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] `esp_extract_boundary`, `esp_parse_multipart`, `esp_multipart_cleanup_paths`
- [x] Text fields, binary payloads (`\0..255`), multiple files per field, empty `filename=""` handling
- [x] `esp_safe_filename()` sanitization, `max_upload_bytes` enforcement with zero orphan temp files
- [x] Verified via `tests/test_multipart.ex` (`eutest` + `euc`)

---

## Block 5 — Multi-Thread HTTP/1.1 Server & `ESP_PROD` (`esp/server.e`)
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] `ESP_DEV = 1`, `ESP_PROD = 2`, `esp_create`, `esp_route` (`"*"` + `:param`), `esp_static`, `esp_use`, `esp_start`, `esp_stop`
- [x] HTTP/1.1 parser/serializer, `Content-Length`, `form-urlencoded`, `multipart/form-data`, `HEAD`, `Set-Cookie`
- [x] Static serving: `"ESP1"` overlay first, then disk mounts with traversal protection, MIME, `ETag`, and `304 Not Modified`
- [x] `ESP_PROD`: `accept()` loop → buffered channel (`chan_create`) → OS worker pool (`std/thread.e`) → `try_call()` crash isolation (`THREAD_CRASH_ISOLATE`)
- [x] Verified via `tests/test_server.ex` (`eutest` + `euc`)

---

## Block 6 — `ESP_DEV` Hot-Reload Mode
**Status:** `[x]` Done (`eutest` + `euc` 100% PASS)

- [x] Tracks `mtime`, size, and content hash of `.esp` pages and transitive `<%@ include %>` files
- [x] Re-transpiles into `.esp_cache/` on demand when changed
- [x] Isolated `eui` subprocess runner returning response, session, and app sync via `stdout` (`__ESP_DEV_RES__:`)
- [x] Compile/runtime errors returned as HTTP `500` without crashing the server
- [x] Verified via `tests/test_server.ex` (`eutest` + `euc`)

---

## Block 7 — Single-Executable Build CLI (`tools/esp_build.ex`)
**Status:** `[x]` Done

- [x] CLI options: `--app`, `--server`, `--pages`, `--public`, `--gen`, `-o/--out`, `--euc`, `-h/--help`
- [x] Pipeline: `esp_build_project` → `euc -D ESP_PROD_BUNDLE` → `esp_overlay_pack` + `"ESP1"` verification
- [x] Tested on `demo/` (`tmp/demo_esp`, 952,934 bytes, 1 overlay asset, `"ESP1"` footer verified)

---

## Block 8 — Demo Application (`demo/`)
**Status:** `[x]` Done

- [x] `demo/ext/esp/simple-server/server.ex` (zero-`ifdef`, automatic `ESP_DEV`/`ESP_PROD` via `esp_create()`)
- [x] `demo/ext/esp/simple-server/pages/partials/header.esp` & `footer.esp`
- [x] `demo/ext/esp/simple-server/pages/index.esp` (XSS-escaped `?name=`, atomic `app_inc`, session)
- [x] `demo/ext/esp/simple-server/pages/upload.esp` (multipart upload to `./uploads/` via `esp_safe_filename`)
- [x] `demo/ext/esp/simple-server/pages/crash_test.esp` (`/crash` → HTTP `500` isolation test)
- [x] `demo/ext/esp/simple-server/public/css/style.css`

---

## Block 9 — End-to-End Validation & Documentation
**Status:** `[x]` Done (100% PASS + docs complete)

- [x] Unit test suite (`eutest`): 5/5 files passing (`100% success`)
- [x] `ESP_DEV` integration: `GET /`, XSS escape, `POST /upload`, `/css/style.css` (`ETag`), live hot-reload verified without restart
- [x] Isolated `ESP_PROD_BUNDLE` binary (`/tmp/esp_isolated_test`, no `pages/` or `public/`): 20/20 parallel `GET /` (`visits=21`), overlay CSS `200` + `If-None-Match` `304`, `POST /upload` saved to `./uploads/`, `GET /crash` `500` → `GET /` `200` (`visits=22`)
- [x] Ecosystem-standard `--**` docstrings (`include/ext/esp/*.e`), `docs/ext/esp/API.md` (77 routines, 4 constants), `docs/ext/esp/README.md`, `docs/ext/esp/ARCHITECTURE.md` (English), and `README.md`
- [x] Legacy prompt document removed and temp directories cleaned

---

## Block 10 — Edge-Case Suite & Benchmarks
**Status:** `[x]` Done (`tests/test_edge_cases.ex` + `benchmarks/bench_esp.ex` + `benchmarks/RESULTS.md`)

- [x] HTTP/1.1 & security edge cases (`400`/`413`/`431`, colon headers, `%00`/`%5c` traversal, query edge cases)
- [x] Compiler edge cases (empty, HTML-only, code-only, `%>` in comments/strings, 1-node & 3-node cycles)
- [x] Multipart & overlay edge cases (`0`-byte files, `../../`, crash upload cleanup, 12-thread storm w/ 60 uploads, corrupt overlay)
- [x] Real bug fixed with regression test: `res_json(1)` colliding with `std/map.e` internal table slot `1` (`g_last_internal_map` guard in `esp/http.e`)
- [x] Micro-benchmarks and `ESP_PROD` HTTP/1.1 throughput/scaling benchmarks reported in [benchmarks/RESULTS.md](benchmarks/RESULTS.md)
