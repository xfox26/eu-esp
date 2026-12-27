# eu-esp Documentation

**ESP (Euphoria Server Pages)** v1 is a multi-thread HTTP/1.1 server and classic-ASP-style `.esp` dynamic page engine for [Threaded Euphoria](https://github.com/xfox26/threaded_euphoria) (Linux & Windows).

## Highlights

- **Single direct API** matching the project design (zero external dependencies beyond `threaded_euphoria` stdlib).
- **`.esp` template compiler:** `<% %>`, `<%= %>` (automatic XSS escaping), `<%== %>`, `<%@ include %>` with circular include detection, and automatic hoisting of `include ...` statements from `<% ... %>` blocks.
- **Automatic mode detection & zero-`ifdef` bundling:** `esp_create()` automatically runs in `ESP_DEV` (hot-reload) under `eui` and switches to `ESP_PROD` (native OS worker pool + auto-registered compiled `.esp` routes) when bundled with `tools/esp_build.ex` (`-D ESP_PROD_BUNDLE`). `ESP_DEV` and `ESP_PROD` remain optional overrides for pure `esp_route()` APIs.
- **Two execution modes:**
  - `ESP_DEV` — hot-reload via isolated `eui` subprocess (`std/process.e:process_run()`) checking page and transitive include `mtime`/size/hash, with `.esp` source-line error mapping.
  - `ESP_PROD` — in-process OS worker pool (`std/thread.e`) with per-request crash isolation (`std/try.e` / `THREAD_CRASH_ISOLATE`).
- **Safe `multipart/form-data` uploads** with `max_upload_bytes`, `esp_safe_filename()`, and automatic temporary file cleanup.
- **Portable single-executable packaging** via `"ESP1"` binary overlay (`tools/esp_build.ex`), serving assets with `shared_freeze()`, MIME detection, `ETag`, and `304 Not Modified`.
- **Standalone mDNS / DNS-SD (`ext/esp/mdns.e`):** zero-coupling `.local` hostname responder, `_http._tcp` / DNS-SD service advertising, and `.local` resolver built on `std/net/socket.e` + `std/thread.e` (with optional `mdns_set_debug(1)` stdout tracing).
- **Modern socket backend:** uses `std/net/socket.e` (`namespace socket`) with `local_address()` ephemeral port reporting across `server.e`, `mdns.e`, tests, and benchmarks.

## Quick Start

```euphoria
include std/map.e
include ext/esp/server.e

procedure hello()
    res_write("Hello, ")
    res_write_escaped(req_query("name", "World"))
end procedure

map:map cfg = map:new()
map:put(cfg, "port", 8080)

-- Mode is automatic: ESP_DEV under `eui`, ESP_PROD when built with tools/esp_build.ex
integer srv = esp_create(cfg)
esp_route(srv, "GET", "/", routine_id("hello"))
esp_start(srv)
```

## Building a Single Portable Executable

```bash
eui tools/esp_build.ex demo/ext/esp/simple-server -o demo/esp_app
```

Copy only `demo/esp_app` (no `pages/` or `public/` needed) to any directory and run:

```bash
./esp_app --port 8080 --workers 4
```

## Documentation

- [Architecture, Philosophy & Lifecycle Guide](./ARCHITECTURE.md) — Didactic walkthrough of how ESP works, threading, `ESP_DEV` vs `ESP_PROD` vs `ESP_PROD_BUNDLE`, and the `"ESP1"` overlay.
- [API Reference](./API.md) — Generated from `--**` docstrings across `include/ext/esp/*.e` (87 routines, 4 constants).
- [Benchmarks & Edge-Case Report](../../../benchmarks/RESULTS.md) — Real `euc` measurements, bug findings, and v1.1 performance notes.
- [Demos](../../../demo/ext/esp/README.md) — Runnable example apps (`simple-server`, `sqlite-notes`, `mdns-discovery`).
- [Roadmap](../../../ROADMAP.md) — Implementation blocks and validation tracking.
