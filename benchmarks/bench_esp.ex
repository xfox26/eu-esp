--****
-- == ESP Performance Benchmark Suite (`benchmarks/bench_esp.ex`)
--
-- Measures:
-- 1. Micro-benchmarks: `html_escape`, `url_encode`/`url_decode`, `esp_safe_filename`,
--    `esp_transpile_file`, `esp_parse_multipart` (1K / 100K / 1M), and `"ESP1"`
--    overlay reads (`shared_freeze()` vs `seek`).
-- 2. Isolation overhead: `try_call()` short-lived OS thread vs direct call.
-- 3. `ESP_PROD` HTTP/1.1 server throughput (req/s) and latency (`p50`, `p95`, `p99`)
--    across worker counts and client concurrency levels.
--

include std/socket.e
include std/thread.e
include std/try.e
include std/map.e
include std/io.e
include std/filesys.e
include std/sort.e
include std/convert.e

include ext/esp/server.e

constant BENCH_HOST = "127.0.0.1"
constant BENCH_PORT = 18975

sequence bdir = "tmp/bench_esp"
filesys:create_directory(bdir & "/pages/partials", 448, 1)
filesys:create_directory(bdir & "/public", 448, 1)
filesys:create_directory(bdir & "/uploads_tmp", 448, 1)

-- ============================================================================
-- Helpers
-- ============================================================================

function percentile_ms(sequence samples_us, atom pct)
	if length(samples_us) = 0 then
		return 0
	end if
	sequence s = sort(samples_us)
	integer idx = floor((pct / 100.0) * (length(s) - 1)) + 1
	if idx < 1 then idx = 1 end if
	if idx > length(s) then idx = length(s) end if
	return s[idx] / 1000.0
end function

function http_get_timed(integer port, sequence raw_req)
	atom t0 = time()
	object sock = sockets:create(sockets:AF_INET, sockets:SOCK_STREAM, 0)
	if atom(sock) then
		return {-1, 0}
	end if
	if sockets:connect(sock, BENCH_HOST, port) != sockets:OK then
		sockets:close(sock)
		return {-1, 0}
	end if
	integer sent = 0
	while sent < length(raw_req) do
		integer n = sockets:send(sock, raw_req[sent + 1 .. $])
		if n <= 0 then
			sockets:close(sock)
			return {-1, 0}
		end if
		sent += n
	end while
	sequence buf = ""
	while 1 do
		object chunk = sockets:receive(sock)
		if atom(chunk) or length(chunk) = 0 then
			exit
		end if
		buf &= chunk
	end while
	sockets:close(sock)
	atom us = (time() - t0) * 10000.0
	integer ok = (length(buf) >= 12 and (match("HTTP/1.1 200", buf) = 1 or match("HTTP/1.1 304", buf) = 1))
	return {ok, us}
end function

-- ============================================================================
-- 1. Micro-benchmarks
-- ============================================================================

printf(1, "=== ESP Micro-Benchmarks (cpus=%d) ===\n", thread_cpu_count())

-- html_escape (plain vs XSS)
sequence plain_1k = repeat('a', 1024)
sequence xss_1k = ""
for i = 1 to 64 do
	xss_1k &= "<a href=\"x\">'&'</a>"
end for
atom t0 = time()
for i = 1 to 50000 do
	html_escape(plain_1k)
end for
atom dt = time() - t0
printf(1, "html_escape plain (1 KiB x 50k):  %.3fs  (%.0f ops/s, %.1f MB/s)\n",
	{dt, 50000 / dt, (50000 * length(plain_1k)) / (dt * 1048576.0)})

t0 = time()
for i = 1 to 50000 do
	html_escape(xss_1k)
end for
dt = time() - t0
printf(1, "html_escape XSS   (%dB x 50k):  %.3fs  (%.0f ops/s, %.1f MB/s)\n",
	{length(xss_1k), dt, 50000 / dt, (50000 * length(xss_1k)) / (dt * 1048576.0)})

-- url_encode / url_decode
sequence url_sample = "nome=João Silva & cia/teste?a=1&b=2#top"
t0 = time()
sequence enc = ""
for i = 1 to 50000 do
	enc = url_encode(url_sample)
end for
dt = time() - t0
printf(1, "url_encode        (%dB x 50k):   %.3fs  (%.0f ops/s)\n", {length(url_sample), dt, 50000 / dt})

t0 = time()
for i = 1 to 50000 do
	url_decode(enc)
end for
dt = time() - t0
printf(1, "url_decode        (%dB x 50k):   %.3fs  (%.0f ops/s)\n", {length(enc), dt, 50000 / dt})

-- esp_safe_filename
t0 = time()
for i = 1 to 50000 do
	esp_safe_filename("../../etc/passwd/../report 2026?.pdf")
end for
dt = time() - t0
printf(1, "esp_safe_filename (50k):          %.3fs  (%.0f ops/s)\n", {dt, 50000 / dt})

-- esp_transpile_file (with include)
io:write_file(bdir & "/pages/partials/hdr.esp", "<header><%= req_query(\"t\", \"ESP\") %></header>\n", io:BINARY_MODE)
io:write_file(bdir & "/pages/bench.esp",
	"<%@ include \"partials/hdr.esp\" %>\n<% for i = 1 to 5 do %><p><%= i %>: Hello</p><% end for %>\n",
	io:BINARY_MODE)
t0 = time()
for i = 1 to 200 do
	esp_transpile_file(bdir & "/pages/bench.esp", bdir & "/bench_out.e")
end for
dt = time() - t0
printf(1, "esp_transpile_file (200x incl):   %.3fs  (%.1f ops/s, %.2f ms/op)\n",
	{dt, 200 / dt, (dt * 1000.0) / 200})

-- esp_parse_multipart (1 KiB, 100 KiB, 1 MiB)
sequence sizes = {1024, 102400, 1048576}
sequence iters = {1000, 100, 20}
sequence b = "BENCHBOUNDARY"
sequence ctype = "multipart/form-data; boundary=" & b
for si = 1 to length(sizes) do
	integer sz = sizes[si]
	integer it = iters[si]
	sequence payload = repeat('Z', sz)
	sequence body = "--" & b & "\r\nContent-Disposition: form-data; name=\"f\"; filename=\"p.bin\"\r\n\r\n" &
		payload & "\r\n--" & b & "--\r\n"
	t0 = time()
	for k = 1 to it do
		map:map r = esp_parse_multipart(ctype, body, 2097152, bdir & "/uploads_tmp")
		esp_multipart_cleanup_paths(map:get(r, "tmp_paths", {}))
	end for
	dt = time() - t0
	printf(1, "multipart parse   (%d KiB x %d): %.3fs  (%.1f ops/s, %.1f MB/s)\n",
		{floor(sz / 1024), it, dt, it / dt, (it * sz) / (dt * 1048576.0)})
end for

-- Overlay ESP1 read: shared_freeze() vs seek
sequence ov_small = repeat('S', 4096)
sequence ov_large = repeat('L', 32768)
io:write_file(bdir & "/public/small.css", ov_small, io:BINARY_MODE)
io:write_file(bdir & "/public/large.bin", ov_large, io:BINARY_MODE)
sequence ov_file = bdir & "/ov_bench"
io:write_file(ov_file, "STUB", io:BINARY_MODE)
esp_overlay_pack(ov_file, bdir & "/public")
esp_overlay_set_freeze_threshold(8192)
esp_overlay_load(ov_file)

t0 = time()
for i = 1 to 20000 do
	esp_overlay_read("/small.css")
end for
dt = time() - t0
printf(1, "overlay frozen 4K (20k reads):    %.3fs  (%.0f ops/s, %.1f MB/s)\n",
	{dt, 20000 / dt, (20000 * length(ov_small)) / (dt * 1048576.0)})

t0 = time()
for i = 1 to 2000 do
	esp_overlay_read("/large.bin")
end for
dt = time() - t0
printf(1, "overlay seek 32K  (2k reads):     %.3fs  (%.0f ops/s, %.1f MB/s)\n",
	{dt, 2000 / dt, (2000 * length(ov_large)) / (dt * 1048576.0)})

-- ============================================================================
-- 2. try_call() OS-thread isolation overhead vs direct call
-- ============================================================================

function noop_fn()
	return 42
end function

t0 = time()
for i = 1 to 10000000 do
	noop_fn()
end for
dt = time() - t0
printf(1, "direct call noop  (10M):          %.3fs  (%.0f ops/s, %.4f us/op)\n",
	{dt, 10000000 / dt, (dt * 1000000.0) / 10000000})

t0 = time()
for i = 1 to 1000 do
	try_call(routine_id("noop_fn"), {})
end for
dt = time() - t0
printf(1, "try_call() noop   (1k threads):   %.3fs  (%.0f ops/s, %.1f us/op)\n",
	{dt, 1000 / dt, (dt * 1000000.0) / 1000})

-- ============================================================================
-- 3. ESP_PROD HTTP/1.1 Server Throughput & Latency
-- ============================================================================

procedure h_ping()
	res_write("pong")
end procedure

procedure h_inc()
	res_write(convert:to_string(app_inc("bench_hits", 1)))
end procedure

procedure run_srv(integer s)
	esp_start(s)
end procedure

function load_worker(integer port, sequence raw_req, integer nreqs)
	integer ok_cnt = 0
	sequence lats = {}
	for i = 1 to nreqs do
		sequence r = http_get_timed(port, raw_req)
		if r[1] = 1 then
			ok_cnt += 1
			lats = append(lats, r[2])
		end if
	end for
	return {ok_cnt, lats}
end function

procedure run_http_bench(sequence bench_name, integer port, sequence raw_req, integer clients, integer reqs_per_client)
	atom start_t = time()
	sequence tids = repeat(0, clients)
	for c = 1 to clients do
		tids[c] = thread_create(routine_id("load_worker"), {port, raw_req, reqs_per_client}, 1)
	end for
	integer total_ok = 0
	sequence all_lats = {}
	for c = 1 to clients do
		sequence jr = thread_join(tids[c])
		if jr[1] = JOIN_OK then
			total_ok += jr[2][1]
			all_lats &= jr[2][2]
		end if
	end for
	atom elapsed = time() - start_t
	atom rps = total_ok / elapsed
	printf(1, "%-30s | c=%2d | ok=%4d | %7.0f req/s | p50=%5.2fms p95=%5.2fms p99=%5.2fms\n", {
		bench_name, clients, total_ok, rps,
		percentile_ms(all_lats, 50),
		percentile_ms(all_lats, 95),
		percentile_ms(all_lats, 99)
	})
end procedure

map:map css_meta = esp_overlay_get_meta("/small.css")
sequence css_etag = map:get(css_meta, "etag", "")

sequence req_ping = "GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
sequence req_inc  = "GET /inc HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
sequence req_s200 = "GET /small.css HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
sequence req_s304 = "GET /small.css HTTP/1.1\r\nHost: 127.0.0.1\r\nIf-None-Match: " & css_etag & "\r\n\r\n"

printf(1, "\n=== ESP_PROD HTTP/1.1 Benchmarks ===\n")
sequence worker_counts = {1, 2, 4, thread_cpu_count()}
integer prev_w = -1
for wi = 1 to length(worker_counts) do
	integer w = worker_counts[wi]
	if w = prev_w then
		continue
	end if
	prev_w = w
	integer port = BENCH_PORT + wi
	map:map cfg = map:new()
	map:put(cfg, "host", BENCH_HOST)
	map:put(cfg, "port", port)
	map:put(cfg, "workers", w)
	map:put(cfg, "mode", ESP_PROD)
	integer srv = esp_create(cfg)
	esp_route(srv, "GET", "/ping", routine_id("h_ping"))
	esp_route(srv, "GET", "/inc", routine_id("h_inc"))
	atom stid = thread_create(routine_id("run_srv"), {srv}, 1)
	for k = 1 to 100 do
		if esp_server_is_running(srv) then exit end if
		thread_sleep(0.01)
	end for

	-- Warmup
	http_get_timed(port, req_ping)
	http_get_timed(port, req_s200)

	run_http_bench(sprintf("ping (w=%d)", w), port, req_ping, 8, 50)
	run_http_bench(sprintf("static 4K 200 (w=%d)", w), port, req_s200, 8, 50)

	if w = 4 then
		printf(1, "\n--- Concurrency sweep (workers=4) ---\n")
		sequence concs = {1, 4, 8, 16, 32}
		for ci = 1 to length(concs) do
			integer c = concs[ci]
			integer n = 40
			if c = 1 then n = 200 end if
			if c >= 16 then n = 25 end if
			run_http_bench("GET /ping", port, req_ping, c, n)
		end for
		run_http_bench("GET /inc (app_inc)", port, req_inc, 16, 25)
		run_http_bench("GET /small.css (200)", port, req_s200, 16, 25)
		run_http_bench("GET /small.css (304)", port, req_s304, 16, 25)
		printf(1, "\n")
	end if

	esp_stop(srv)
	thread_join(stid)
end for

esp_overlay_unload()
printf(1, "Benchmark complete.\n")
