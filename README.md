# eu-esp — Euphoria Server Pages

Multi-thread HTTP/1.1 server and classic-ASP-style `.esp` dynamic page engine for [Threaded Euphoria](https://github.com/xfox26/threaded_euphoria) (Linux & Windows).

## Features (v1)

- Multi-thread HTTP/1.1 server (`accept` loop + buffered channel + native OS worker pool via `std/thread.e`)
- `.esp` template preprocessor (`<% %>`, `<%= %>` with XSS escaping, `<%== %>`, `<%@ include %>` with circular include detection, and automatic `include ...` hoisting from `<% ... %>` blocks)
- Safe `multipart/form-data` uploads with `max_upload_bytes`, `esp_safe_filename()`, and automatic temp file cleanup
- `ESP_DEV` hot-reload via isolated `eui` subprocess (`std/process.e:process_run()`) with `.esp` source-line error mapping
- `ESP_PROD` in-process worker pool with per-request crash isolation (`std/try.e` / `THREAD_CRASH_ISOLATE`)
- Automatic mode selection & zero-`ifdef` bundling (`esp_create()` defaults to `ESP_DEV` under `eui`, and auto-switches to `ESP_PROD` + registers compiled `.esp` routes when built with `tools/esp_build.ex`)
- Portable single-file executable packaging with `"ESP1"` binary overlay (`tools/esp_build.ex`)
- Static file serving with MIME detection, path traversal protection, and `ETag` / `304 Not Modified`
- Standalone mDNS / DNS-SD module (`include/ext/esp/mdns.e`) for `.local` announcements, service discovery, and resolution over `std/net/socket.e` (100% decoupled from HTTP modules)
- Modern `std/net/socket.e` backend across `server.e`, `mdns.e`, tests, and benchmarks (including `local_address()` for ephemeral port binding)

## Quick Start

Run the simple server demo in hot-reload development mode:

```bash
eui demo/ext/esp/simple-server/server.ex --port 8080
```

Build a self-contained portable binary (`ESP_PROD_BUNDLE` + `"ESP1"` overlay):

```bash
eui tools/esp_build.ex demo/ext/esp/simple-server -o tmp/demo_esp
```

Run all tests (unit, integration, edge cases, and mDNS):

```bash
eutest -verbose tests/test_http.ex tests/test_compiler.ex tests/test_overlay.ex tests/test_multipart.ex tests/test_server.ex tests/test_edge_cases.ex tests/test_mdns.ex
```

## Documentation

- [Demos](demo/ext/esp/README.md) (`simple-server`, `sqlite-notes`, `mdns-discovery`)
- [Documentation Overview](docs/ext/esp/README.md)
- [Architecture, Philosophy & Lifecycle](docs/ext/esp/ARCHITECTURE.md)
- [API Reference](docs/ext/esp/API.md) — all 87 public routines and 4 constants in `include/ext/esp/*.e`
- [Benchmarks & Edge-Case Report](benchmarks/RESULTS.md)
- [Roadmap](ROADMAP.md) — all v1 blocks completed (0–10)
- [Agent Conventions](AGENTS.md)

## License

MIT — see [LICENSE](LICENSE).
