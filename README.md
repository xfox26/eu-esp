# eu-esp — Euphoria Server Pages

Multi-thread HTTP/1.1 server and classic-ASP-style `.esp` dynamic page engine for [Threaded Euphoria](https://github.com/xfox26/threaded_euphoria) (Linux & Windows).

## Features (Planned v1)

- Multi-thread HTTP/1.1 server (`accept` loop + buffered channel + native OS worker pool via `std/thread.e`)
- `.esp` template preprocessor (`<% %>`, `<%= %>` with XSS escaping, `<%== %>`, `<%@ include %>`)
- Safe `multipart/form-data` uploads with size limits and temp file cleanup
- `ESP_DEV` hot-reload via isolated subprocess
- `ESP_PROD` in-process worker pool with per-request crash isolation (`THREAD_CRASH_ISOLATE`)
- Portable single-file executable packaging with `"ESP1"` binary overlay (`tools/esp_build.ex`)
- Static file serving with MIME detection and `ETag` / `304 Not Modified`

## Specification

See [prompt_inicial.md](prompt_inicial.md) for the full design and validation criteria, and [AGENTS.md](AGENTS.md) for project conventions.

## License

MIT — see [LICENSE](LICENSE).
