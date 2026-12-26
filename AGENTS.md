# AGENTS.md — `eu-esp` (Euphoria Server Pages)

## Project Overview
- **Project:** **ESP (Euphoria Server Pages)** v1 for `threaded_euphoria` (Linux & Windows).
- **Goal:** Multi-thread HTTP/1.1 server with classic-ASP-style `.esp` dynamic pages, `multipart/form-data` uploads, `ESP_DEV` hot-reload, `ESP_PROD` in-process worker pool, and single-file portable executable bundling via `"ESP1"` binary overlay appended to `euc` output.
- **Specification:** See [prompt_inicial.md](prompt_inicial.md) for the full architecture, public API surface, and mandatory validation criteria.
- **License:** MIT (Douglas Pereira).

## Project-Specific Overrides (READ FIRST)
These rules override the general ecosystem defaults for `eu-esp`:
1. **No 2-layer API (simple/full):** `SPEC_API_STYLE.md`'s 2-layer progressive-disclosure API pattern does **not** apply to `eu-esp`. Expose one direct, clean public API matching `prompt_inicial.md` (`esp/server.e`, `esp/http.e`, `esp/multipart.e`, `esp/compiler.e`, `esp/overlay.e`).
2. **No dummy return discards:** Threaded Euphoria supports calling functions without using their return value. Do **not** write `{} = func(...)`, `_ = func(...)`, or other discard workarounds.

## Shared Ecosystem Hub
Reference `/home/doug/eu-ecosystem/` for applicable standards (ignoring the 2-layer API rule above):
- `INSIGHTS_SHARED.md` — cross-repo lessons from `threaded_euphoria` (note `[EINS-003]` `-batch </dev/null` for Windows `.exe` under WSL2 interop, `[EINS-006]` global snapshot on `thread_create()`, `[EINS-009]` WSL2 ~3.8 GiB RAM limit `-j2`, `[EINS-010]` `std/thread.e` API).
- `CI_MATRIX.md` — target platforms (`linux-x64`, `linux-x86`, `linux-arm64`, `linux-arm`, `windows-x64`, `windows-x86`) and compiler flags.
- `DOCS_TEMPLATE.md` — `--**` Markdown docstring style if generating API docs with `gen_ext_docs.py`.

## Local Toolchain (Important)
- `/home/doug/.local/bin/eui` is the **bootstrap Euphoria v4.1.0** interpreter — do **not** use it for ESP!
- Use the **`threaded_euphoria`** binaries built in `/home/doug/threadEU/source/build-linux-x64/`:
  - `eui`: `/home/doug/threadEU/source/build-linux-x64/eui` (`v4.2.0-threaded.7`)
  - `euc`: `/home/doug/threadEU/source/build-linux-x64/euc`
  - `eutest`: `/home/doug/threadEU/source/build-linux-x64/eutest`
- Cross-platform builds exist under `/home/doug/threadEU/source/build-<platform>/`.
- Under WSL2 interop, always pass `-batch </dev/null` when running Windows `.exe` binaries and use relative paths.

## Planned Repository Structure
```text
esp/
  server.e      # Multi-thread HTTP/1.1 server, routing, middleware, static ETag/304, graceful shutdown
  http.e        # Request/Response/Upload/Session/App/Utility API (per-thread/request context)
  multipart.e   # Safe multipart/form-data parser with max_upload_bytes and tmp cleanup
  compiler.e    # .esp -> .e preprocessor and routes_gen.e generator
  overlay.e     # Binary overlay ("ESP1") packager and runtime reader
tools/
  esp_build.ex  # CLI builder for ESP_PROD_BUNDLE single executable
demo/           # Full demo app (server.ex, pages/, public/)
tests/          # Unit and integration tests
```

## Implementation Notes
- Keep dependencies strictly within `threaded_euphoria` stdlib (`std/thread.e`, `std/try.e`, `std/socket.e`, etc.).
- Error isolation: `std/try.e` (`try_call` / `try_proc`) executes a routine inside an isolated OS worker thread under `THREAD_CRASH_ISOLATE`. In `euc` release builds, hardware traps (like unchecked div-by-zero) are omitted unless triggered via `crash()` or `euc -debug`.
- Ensure Linux and Windows compatibility (path separators, sockets, newline handling).
- Keep generated artifacts (`.esp_cache/`, `build_gen/`, `tmp/`, `uploads/`) out of Git.
- Workaround: in `threaded_euphoria` `euc` release builds, `filesys:move_file(src, dest, 1)` (overwrite=1) segfaults inside `std/filesys.e:2435` (`temp_file(dest)` path); delete `dest` first and call `filesys:move_file(src, dest, 0)` with `copy_file`+`delete_file` fallback.
- Known edge case to revisit in Bloco 10: `std/map.e` handles are integer indices into `eumem:ram_space` starting at 1, so `res_json(small_int)` can collide with a live map handle if `map:map(data)` is checked blindly.
- Never pass binary payloads containing `\0` bytes through `sprintf("%s", ...)` (Euphoria truncates `%s` at NUL); concatenate with `&`.
- Never return `std/map.e` handles across `thread_create()` / `try_call()` boundaries — always return plain Euphoria sequences.
- In `ESP_DEV`, requests are handled inline on the accept thread to serialize dev subprocess snapshot sync and avoid a `threaded_euphoria` `eui`-only `signal 11` during worker-thread teardown after `dispatch_dev_esp()` (passes under `euc`).

## Git & Workflow Rules
- Git identity: `Douglas Pereira <xfox26@gmail.com>`.
- Remote: `https://github.com/xfox26/eu-esp`.
- Default branch: `master`.
- Before finishing implementation, run all mandatory validations from `prompt_inicial.md` (unit tests, `ESP_DEV` integration + hot-reload, and isolated `ESP_PROD` + `"ESP1"` overlay binary test in `/tmp/esp_isolated_test`).
