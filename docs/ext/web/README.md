# eu-web Documentation

**eu-web (Euphoria Web Pages)** v1 is a multi-thread HTTP/1.1 server and classic-ASP-style `.eup` dynamic page engine for [Threaded Euphoria](https://github.com/xfox26/threaded_euphoria) (Linux & Windows).

## Highlights

- **Single direct API** matching the project design (zero external dependencies beyond `threaded_euphoria` stdlib).
- **`.eup` template compiler:** `<% %>`, `<%= %>` (automatic XSS escaping), `<%== %>`, `<%@ include %>` with circular include detection, and automatic hoisting of `include ...` statements from `<% ... %>` blocks.
- **Automatic mode detection & zero-`ifdef` bundling:** `web_create()` automatically runs in `WEB_DEV` (hot-reload) under `eui` and switches to `WEB_PROD` (native OS worker pool + auto-registered compiled `.eup` routes) when bundled with `tools/web_build.ex` (`-D WEB_PROD_BUNDLE`). `WEB_DEV` and `WEB_PROD` remain optional overrides for pure `web_route()` APIs.
- **Two execution modes:**
  - `WEB_DEV` — hot-reload via isolated `eui` subprocess (`std/process.e:process_run()`) checking page and transitive include `mtime`/size/hash, with `.eup` source-line error mapping.
  - `WEB_PROD` — in-process OS worker pool (`std/thread.e`) with per-request crash isolation (`std/try.e` / `THREAD_CRASH_ISOLATE`).
- **Safe `multipart/form-data` uploads** with `max_upload_bytes`, `web_safe_filename()`, and automatic temporary file cleanup.
- **Portable single-executable packaging** via `"WEB1"` binary overlay (`tools/web_build.ex`), serving assets with `shared_freeze()`, MIME detection, `ETag`, and `304 Not Modified`.
- **Standalone mDNS / DNS-SD (`ext/web/mdns.e`):** zero-coupling `.local` hostname responder, `_http._tcp` / DNS-SD service advertising, and `.local` resolver built on `std/net/socket.e` + `std/thread.e` (with optional `mdns_set_debug(1)` stdout tracing).
- **Modern socket backend:** uses `std/net/socket.e` (`namespace socket`) with `local_address()` ephemeral port reporting across `server.e`, `mdns.e`, tests, and benchmarks.

## Quick Start

```euphoria
include std/map.e
include ext/web/server.e

procedure hello()
    res_write("Hello, ")
    res_write_escaped(req_query("name", "World"))
end procedure

map:map cfg = map:new()
map:put(cfg, "port", 8080)

-- Mode is automatic: WEB_DEV under `eui`, WEB_PROD when built with tools/web_build.ex
integer srv = web_create(cfg)
web_route(srv, "GET", "/", routine_id("hello"))
web_start(srv)
```

## Building a Single Portable Executable

```bash
eui tools/web_build.ex demo/ext/web/simple-server -o demo/web_app
```

Copy only `demo/web_app` (no `pages/` or `public/` needed) to any directory and run:

```bash
./web_app --port 8080 --workers 4
```

## Documentation

- [Architecture, Philosophy & Lifecycle Guide](./ARCHITECTURE.md) — Didactic walkthrough of how eu-web works, threading, `WEB_DEV` vs `WEB_PROD` vs `WEB_PROD_BUNDLE`, and the `"WEB1"` overlay.
- [API Reference](./API.md) — Generated from `--**` docstrings across `include/ext/web/*.e` (88 routines, 19 constants).
- [Benchmarks & Edge-Case Report](../../../benchmarks/RESULTS.md) — Real `euc` measurements, bug findings, and v1.1 performance notes.
- [Demos](../../../demo/ext/web/README.md) — Runnable example apps (`simple-server`, `sqlite-notes`, `mdns-discovery`).
- [Roadmap](../../../ROADMAP.md) — Implementation blocks and validation tracking.
