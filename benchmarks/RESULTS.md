# Edge-Case & Benchmark Report — `eu-esp` v1 (Block 10)

> **Note:** This benchmark was recorded when the project was named `eu-esp` (before renaming to `eu-web` / `Euphoria Web Pages` in `v0.2.0`).

> Real results collected with `threaded_euphoria v4.2.0-threaded.8` (`6fb90b1`), translated with `euc` release (`linux-x64`, 8 logical CPUs, WSL2).

---

## 1. Bugs & Findings

| ID | Origin | Finding | Action |
| :--- | :--- | :--- | :--- |
| **EC-01** | `eu-esp` (`esp/http.e`) | **`res_json(1)` collided with `std/map.e`'s internal lookup map:** `std/map.e` stores map handles as integers `1..N` in `eumem:ram_space`, where slot `1` is an internal power-of-2 table. Calling `res_json(1)` returned `{"256":9,...,"1":1,...,"67108864":27,...}` instead of `"1"`. | **Fixed:** `esp/http.e` records `g_last_internal_map` (the highest handle allocated during module init) and only treats `data` as a map when `data > g_last_internal_map`. Added a regression assertion in `tests/test_edge_cases.ex`. *(Residual note: integers `> g_last_internal_map` colliding with a live user `map:new()` handle remain ambiguous in Euphoria without tagged types — same as `[RISK-032]` in `eu-json`.)* |
| **EC-02** | `threaded_euphoria` (`euc` release) | **Wrong arity in `thread_create()`:** `eui` raises a clear runtime error (`expects 1 argument(s), got 3`), whereas `euc` release triggers `SIGSEGV` directly (hit while authoring `bench_esp.ex`). | Fixed `load_worker(port, raw_req, nreqs)` signature in `benchmarks/bench_esp.ex`. |
| **EC-03** | `benchmarks/bench_esp.ex` | **`time()` quantization:** on Linux, `time()` has `10 ms` tick granularity, yielding `0.00ms`/`0.10ms` buckets for individual request latencies. Aggregate throughput (`req/s` over hundreds of requests) is accurate. | Documented here; v1.1 can use `clock_gettime(CLOCK_MONOTONIC)` for sub-ms `p50`/`p95`/`p99`. |

### Edge Cases Verified (`tests/test_edge_cases.ex` — 100% PASS on `eui` and `euc`)

- **HTTP/1.1 & Security:** malformed request line (`400`), invalid `Content-Length` (`400`), body exceeding `max_body_bytes` (`413`), headers exceeding `64 KiB` (`431`), headers containing `:` in values, repeated/empty/`%ZZ` query parameters, `%00` traversal (`404`), and `%5c` traversal (`404`).
- **`.esp` Compiler:** empty file, HTML-only (`\r\n`), code-only `<% %>`, `%>` inside comments (`--`, `/* */`) and strings (`"..."`, `` `...` ``), direct self-cycle (`a -> a`), 3-node cycle (`c1 -> c2 -> c3 -> c1`), empty `<%= %>`, and unknown directive.
- **Multipart & Uploads:** `0`-byte file, `filename="../../"`, automatic cleanup of `tmp_path` even when the handler calls `crash()`, and a **12-thread storm** mixing `GET /race-inc`, static files, and **60 concurrent uploads** (zero orphans in `uploads_tmp`, all 60 saved uniquely).
- **`"ESP1"` Overlay:** `0`-byte asset, spaces in URL path (`/sub/hello world.txt`), corrupt `index_size`, and file smaller than the 16-byte footer (graceful failure, no crash).
- **Concurrency & Isolation:** first-time `app_inc` creation race (`60/60`), concurrent `session_set` on distinct keys under the same `ESP_SID` (`v1:v2`), and zero status/header/cookie/body leakage across 12 consecutive requests after `/leak`.

---

## 2. Micro-Benchmarks (`euc` release, `cpus=8`)

| Operation | Workload | Elapsed | Throughput | Cost/op |
| :--- | :--- | ---: | ---: | ---: |
| `html_escape` (no escape) | 1 KiB × 50,000 | 0.360 s | **138,889 ops/s** (135.6 MB/s) | 7.2 µs |
| `html_escape` (heavy XSS) | 1,216 B × 50,000 | 1.180 s | **42,373 ops/s** (49.1 MB/s) | 23.6 µs |
| `url_encode` | 40 B × 50,000 | 0.030 s | **1,666,667 ops/s** | 0.6 µs |
| `url_decode` | 66 B × 50,000 | 0.030 s | **1,666,667 ops/s** | 0.6 µs |
| `esp_safe_filename` | 50,000 calls | 0.040 s | **1,250,000 ops/s** | 0.8 µs |
| `esp_transpile_file` (w/ include) | 200 files | 0.080 s | **2,500 ops/s** | 0.40 ms |
| `esp_parse_multipart` (1 KiB) | 1,000× | 0.050 s | **20,000 ops/s** (19.5 MB/s) | 50 µs |
| `esp_parse_multipart` (100 KiB) | 100× | 0.110 s | **909 ops/s** (88.8 MB/s) | 1.10 ms |
| `esp_parse_multipart` (1 MiB) | 20× | 0.340 s | **58.8 ops/s** (58.8 MB/s) | 17.0 ms |
| Overlay `"ESP1"` `shared_freeze()` 4 KiB | 20,000 reads | 0.320 s | **62,500 ops/s** (244.1 MB/s) | 16 µs |
| Overlay `"ESP1"` `seek` 32 KiB | 2,000 reads | 0.260 s | **7,692 ops/s** (240.4 MB/s) | 130 µs |
| Direct call `noop_fn()` | 10,000,000× | < 0.010 s | *(below `time()` resolution)* | < 1 ns |
| `try_call()` `noop_fn()` (OS thread) | 1,000× | 0.990 s | **1,010 ops/s** | **990 µs** |

---

## 3. HTTP/1.1 Server Benchmarks (`ESP_PROD`, `euc` release)

### Worker Scaling (`c = 8` clients, `400` requests each)

| Workers | `GET /ping` (with `try_call()`) | `GET /small.css` 4 KiB (`shared_freeze()` overlay) |
| :---: | ---: | ---: |
| `1` | 656 req/s | 8,000 req/s |
| `2` | 1,212 req/s | 10,000 req/s |
| `4` | **1,290 req/s** | **13,333 req/s** |
| `8` | 1,212 req/s | 10,000 req/s |

### Concurrency Sweep (`workers = 4`)

| Route | Clients | OK Requests | Throughput | `p50` / `p95` / `p99` |
| :--- | :---: | :---: | ---: | :--- |
| `GET /ping` | 1 | 200 | 667 req/s | 0.00 / 0.10 / 0.10 ms |
| `GET /ping` | 4 | 160 | 1,231 req/s | 0.00 / 0.10 / 0.10 ms |
| `GET /ping` | 8 | 320 | 1,231 req/s | 0.10 / 0.10 / 0.10 ms |
| `GET /ping` | 16 | 400 | **1,429 req/s** | 0.10 / 0.20 / 0.20 ms |
| `GET /ping` | 32 | 800 | 1,404 req/s | 0.20 / 0.30 / 0.30 ms |
| `GET /inc` (atomic `app_inc`) | 16 | 400 | 1,250 req/s | 0.10 / 0.20 / 0.20 ms |
| `GET /small.css` (`200` overlay) | 16 | 400 | 10,000 req/s | 0.00 / 0.10 / 0.10 ms |
| `GET /small.css` (`304` `If-None-Match`) | 16 | 400 | **13,333 req/s** | 0.00 / 0.00 / 0.10 ms |

*(Note on `p50`/`p95`/`p99`: see **EC-03** above regarding `time()` quantization.)*

---

## 4. Primary Bottleneck & v1.1 Recommendations

1. **`try_call()` OS-thread lifecycle overhead (~990 µs/req) dominates dynamic routes:**
   - Static overlay assets (`shared_freeze()`, bypassing `try_call()`) reach **13,333 req/s** at `w=4`.
   - Dynamic routes (`GET /ping`) plateau at **~1,429 req/s** (~9× slower than static assets) and stop scaling past `w=4` due to spawning/joining an OS thread per request rather than HTTP parsing or `app_inc`.
   - **v1.1 ideas:**
     - Optional `isolate_per_request` config flag (`1` safe default; `0` for high-throughput routes running directly in pool workers).
     - `HTTP/1.1 Keep-Alive` support to reduce TCP `accept`/`connect`/`close` churn.
     - Supervisor-based worker restart on crash instead of spawning a fresh thread on every request.
2. **`res_json()` integer ambiguity:** consider an explicit JSON helper or keep literal JSON strings (`res_json("{\"k\":1}")`) to avoid `std/map.e` handle collisions altogether.
