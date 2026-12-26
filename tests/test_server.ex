include std/unittest.e
include std/error.e
include std/socket.e
include std/thread.e
include std/map.e
include std/io.e
include std/filesys.e
include std/text.e
include std/convert.e

include ext/esp/server.e

constant TEST_HOST = "127.0.0.1"
constant PROD_PORT = 18921
constant DEV_PORT  = 18922
constant EUI_BIN   = "/home/doug/threadEU/source/build-linux-x64/eui"

sequence base = "tmp/test_server"
if not filesys:file_exists(base & "/public/css") then
	filesys:create_directory(base & "/public/css", 448, 1)
end if
if not filesys:file_exists(base & "/pages/partials") then
	filesys:create_directory(base & "/pages/partials", 448, 1)
end if
if not filesys:file_exists(base & "/uploads_tmp") then
	filesys:create_directory(base & "/uploads_tmp", 448, 1)
end if
if not filesys:file_exists(base & "/uploads_saved") then
	filesys:create_directory(base & "/uploads_saved", 448, 1)
end if

-- Write static fixture
sequence css_content = "body { font-family: sans-serif; color: #222; }\n"
io:write_file(base & "/public/css/style.css", css_content, io:BINARY_MODE)

-- ============================================================================
-- Minimal HTTP/1.1 client helper for integration tests
-- ============================================================================

function http_request(integer port, sequence raw_req)
	object sock = sockets:create(sockets:AF_INET, sockets:SOCK_STREAM, 0)
	if atom(sock) then
		return {0, map:new(), ""}
	end if
	if sockets:connect(sock, TEST_HOST, port) != sockets:OK then
		sockets:close(sock)
		return {0, map:new(), ""}
	end if

	integer sent = 0
	while sent < length(raw_req) do
		integer n = sockets:send(sock, raw_req[sent + 1 .. $])
		if n <= 0 then
			sockets:close(sock)
			return {0, map:new(), ""}
		end if
		sent += n
	end while

	sequence buf = ""
	while 1 do
		sequence sel = sockets:select({sock}, {}, {sock}, 5, 0)
		if length(sel) = 0 or not sel[1][sockets:SELECT_IS_READABLE] then
			exit
		end if
		object chunk = sockets:receive(sock)
		if atom(chunk) or length(chunk) = 0 then
			exit
		end if
		buf &= chunk
	end while
	sockets:close(sock)

	integer sep = match("\r\n\r\n", buf)
	if sep = 0 then
		return {0, map:new(), buf}
	end if
	sequence hdr_block = buf[1 .. sep - 1]
	sequence body = ""
	if sep + 4 <= length(buf) then
		body = buf[sep + 4 .. $]
	end if

	integer status = 0
	map:map hdrs = map:new()
	integer i = 1
	integer line_no = 1
	while i <= length(hdr_block) do
		integer nl = find('\n', hdr_block, i)
		sequence line = ""
		if nl > 0 then
			line = hdr_block[i .. nl - 1]
			i = nl + 1
		else
			line = hdr_block[i .. $]
			i = length(hdr_block) + 1
		end if
		if length(line) > 0 and line[$] = '\r' then
			line = line[1 .. $ - 1]
		end if
		if line_no = 1 then
			integer sp1 = find(' ', line)
			if sp1 > 0 then
				integer sp2 = find(' ', line, sp1 + 1)
				sequence code_str = ""
				if sp2 > 0 then
					code_str = line[sp1 + 1 .. sp2 - 1]
				else
					code_str = line[sp1 + 1 .. $]
				end if
				status = convert:to_number(code_str)
			end if
		else
			integer col = find(':', line)
			if col > 0 then
				map:put(hdrs, text:lower(text:trim(line[1 .. col - 1])), text:trim(line[col + 1 .. $]))
			end if
		end if
		line_no += 1
	end while

	return {status, hdrs, body}
end function

procedure wait_server_ready(integer srv)
	for i = 1 to 100 do
		if esp_server_is_running(srv) then
			return
		end if
		thread_sleep(0.02)
	end for
end procedure

procedure run_srv(integer srv)
	esp_start(srv)
end procedure

-- ============================================================================
-- Route handlers & middleware for ESP_PROD tests
-- ============================================================================

procedure mw_powered_by()
	res_header("X-MW", "esp-v1")
end procedure

procedure h_hello()
	res_write("Hello ")
	res_write_escaped(req_query("name", "World"))
end procedure

procedure h_user()
	res_json("{\"id\":\"" & req_param("id", "") & "\"}")
end procedure

procedure h_form()
	res_write("user=" & req_form("user", "") & ";lang=" & req_form("lang", ""))
end procedure

procedure h_upload()
	if not req_has_file("file") then
		res_status(400)
		res_write("no file")
		return
	end if
	map:map fi = req_file("file")
	sequence safe = map:get(fi, "filename", "")
	sequence dest = base & "/uploads_saved/" & safe
	integer ok = req_file_save(fi, dest)
	if not ok then
		res_status(500)
		res_write("save failed")
		return
	end if
	res_write("saved:" & safe & ":" & convert:to_string(map:get(fi, "size", 0)))
end procedure

procedure h_inc()
	atom n = app_inc("prod_hits", 1)
	res_write(convert:to_string(n))
end procedure

procedure h_crash()
	res_write("partial-output-should-be-discarded")
	crash("intentional route boom")
end procedure

-- ============================================================================
-- Part 1: ESP_PROD integration tests
-- ============================================================================

map:map pcfg = map:new()
map:put(pcfg, "host", TEST_HOST)
map:put(pcfg, "port", PROD_PORT)
map:put(pcfg, "workers", 4)
map:put(pcfg, "mode", ESP_PROD)
map:put(pcfg, "static_dir", base & "/public")
map:put(pcfg, "upload_tmp_dir", base & "/uploads_tmp")
map:put(pcfg, "max_upload_bytes", 1024)

integer psrv = esp_create(pcfg)
esp_use(psrv, routine_id("mw_powered_by"))
esp_route(psrv, "GET", "/hello", routine_id("h_hello"))
esp_route(psrv, "GET", "/users/:id", routine_id("h_user"))
esp_route(psrv, "POST", "/form", routine_id("h_form"))
esp_route(psrv, "POST", "/upload", routine_id("h_upload"))
esp_route(psrv, "GET", "/inc", routine_id("h_inc"))
esp_route(psrv, "GET", "/crash", routine_id("h_crash"))

atom ptid = thread_create(routine_id("run_srv"), {psrv}, 1)
wait_server_ready(psrv)
test_equal("ESP_PROD server is running", 1, esp_server_is_running(psrv))

-- 1. GET with XSS query + middleware header
sequence r1 = http_request(PROD_PORT,
	"GET /hello?name=%3Cscript%3E HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("PROD GET /hello status", 200, r1[1])
test_equal("PROD GET /hello escaped body", "Hello &lt;script&gt;", r1[3])
test_equal("PROD middleware header present", "esp-v1", map:get(r1[2], "x-mw", ""))

-- 2. Dynamic route param :id + JSON
sequence r2 = http_request(PROD_PORT,
	"GET /users/42 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("PROD GET /users/42 status", 200, r2[1])
test_equal("PROD GET /users/42 json body", "{\"id\":\"42\"}", r2[3])
test_equal("PROD GET /users/42 content-type", "application/json; charset=utf-8", map:get(r2[2], "content-type", ""))

-- 3. POST form-urlencoded
sequence fbody = "user=doug&lang=euphoria"
sequence r3 = http_request(PROD_PORT,
	sprintf("POST /form HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: %d\r\n\r\n%s",
	{length(fbody), fbody}))
test_equal("PROD POST /form status", 200, r3[1])
test_equal("PROD POST /form body", "user=doug;lang=euphoria", r3[3])

-- 4. POST multipart upload (with traversal filename sanitized)
sequence b = "ESPSRVBOUND"
sequence bin_up = {0, 1, 2, 127, 255, 'O', 'K'}
sequence mp_body =
	"--" & b & "\r\n" &
	"Content-Disposition: form-data; name=\"file\"; filename=\"../../etc/demo.bin\"\r\n" &
	"Content-Type: application/octet-stream\r\n\r\n" &
	bin_up & "\r\n" &
	"--" & b & "--\r\n"
sequence r4 = http_request(PROD_PORT,
	sprintf("POST /upload HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: multipart/form-data; boundary=%s\r\nContent-Length: %d\r\n\r\n",
	{b, length(mp_body)}) & mp_body)
test_equal("PROD POST /upload status", 200, r4[1])
test_equal("PROD POST /upload body", "saved:demo.bin:7", r4[3])
test_equal("PROD uploaded binary exact", bin_up, io:read_file(base & "/uploads_saved/demo.bin", io:BINARY_MODE))

-- 5. Static file MIME + ETag + 304 Not Modified
sequence r5 = http_request(PROD_PORT,
	"GET /css/style.css HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("PROD static CSS status", 200, r5[1])
test_equal("PROD static CSS mime", "text/css; charset=utf-8", map:get(r5[2], "content-type", ""))
test_equal("PROD static CSS body", css_content, r5[3])
sequence etag = map:get(r5[2], "etag", "")
test_true("PROD static CSS has ETag", length(etag) > 0)

sequence r5b = http_request(PROD_PORT,
	"GET /css/style.css HTTP/1.1\r\nHost: 127.0.0.1\r\nIf-None-Match: " & etag & "\r\n\r\n")
test_equal("PROD static If-None-Match 304", 304, r5b[1])
test_equal("PROD static 304 empty body", "", r5b[3])

-- 6. Path traversal blocked
sequence r6 = http_request(PROD_PORT,
	"GET /%2e%2e/%2e%2e/etc/passwd HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("PROD traversal blocked 404", 404, r6[1])

-- 7. Crash isolation: /crash -> 500, next /hello -> 200
sequence r7 = http_request(PROD_PORT,
	"GET /crash HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("PROD /crash returns 500", 500, r7[1])
test_true("PROD /crash discards partial output", match("partial-output-should-be-discarded", r7[3]) = 0)
sequence r7b = http_request(PROD_PORT,
	"GET /hello?name=alive HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("PROD alive after crash", 200, r7b[1])
test_equal("PROD alive body", "Hello alive", r7b[3])

-- 8. Concurrent requests incrementing app_inc atomically
constant CONC_THREADS = 8
constant REQS_PER_THREAD = 10

function client_inc_worker(integer nreqs)
	integer ok_cnt = 0
	for i = 1 to nreqs do
		sequence rr = http_request(PROD_PORT,
			"GET /inc HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
		if rr[1] = 200 then
			ok_cnt += 1
		end if
	end for
	return ok_cnt
end function

sequence ctids = repeat(0, CONC_THREADS)
for i = 1 to CONC_THREADS do
	ctids[i] = thread_create(routine_id("client_inc_worker"), {REQS_PER_THREAD}, 1)
end for
integer total_ok = 0
for i = 1 to CONC_THREADS do
	sequence jr = thread_join(ctids[i])
	if jr[1] = JOIN_OK then
		total_ok += jr[2]
	end if
end for
test_equal("PROD concurrent requests all 200", CONC_THREADS * REQS_PER_THREAD, total_ok)
test_equal("PROD concurrent app_inc exact", CONC_THREADS * REQS_PER_THREAD, app_get("prod_hits", -1))

esp_stop(psrv)
thread_join(ptid)
test_equal("PROD stopped cleanly", 0, esp_server_is_running(psrv))

-- ============================================================================
-- Part 2: ESP_DEV hot-reload integration tests
-- ============================================================================

sequence eui_exe = EUI_BIN
if not filesys:file_exists(eui_exe) then
	eui_exe = "eui"
end if

io:write_file(base & "/pages/partials/header.esp", "<header>HDR-V1</header>", io:BINARY_MODE)
io:write_file(base & "/pages/index.esp",
	"<%@ include \"partials/header.esp\" %>|V1|<%= req_query(\"name\", \"dev\") %>",
	io:BINARY_MODE)

map:map dcfg = map:new()
map:put(dcfg, "host", TEST_HOST)
map:put(dcfg, "port", DEV_PORT)
map:put(dcfg, "workers", 2)
map:put(dcfg, "mode", ESP_DEV)
map:put(dcfg, "pages_dir", base & "/pages")
map:put(dcfg, "static_dir", base & "/public")
map:put(dcfg, "cache_dir", base & "/dev_cache")
map:put(dcfg, "upload_tmp_dir", base & "/uploads_tmp")
map:put(dcfg, "eui_path", eui_exe)

integer dsrv = esp_create(dcfg)
atom dtid = thread_create(routine_id("run_srv"), {dsrv}, 1)
wait_server_ready(dsrv)

sequence d1 = http_request(DEV_PORT,
	"GET /?name=%3Cscript%3E HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("DEV initial GET / status", 200, d1[1])
test_equal("DEV initial GET / escaped body", "<header>HDR-V1</header>|V1|&lt;script&gt;", d1[3])

-- Live edit index.esp WITHOUT restarting server
io:write_file(base & "/pages/index.esp",
	"<%@ include \"partials/header.esp\" %>|V2|<%= req_query(\"name\", \"dev\") %>",
	io:BINARY_MODE)
sequence d2 = http_request(DEV_PORT,
	"GET /?name=hot HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("DEV hot-reload page status", 200, d2[1])
test_equal("DEV hot-reload page body", "<header>HDR-V1</header>|V2|hot", d2[3])

-- Live edit included partial WITHOUT restarting server
io:write_file(base & "/pages/partials/header.esp", "<header>HDR-V2</header>", io:BINARY_MODE)
sequence d3 = http_request(DEV_PORT,
	"GET /?name=inc HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("DEV hot-reload partial status", 200, d3[1])
test_equal("DEV hot-reload partial body", "<header>HDR-V2</header>|V2|inc", d3[3])

-- Inject syntax/compile error -> HTTP 500, fix -> HTTP 200
io:write_file(base & "/pages/index.esp", "<% unclosed", io:BINARY_MODE)
sequence d4 = http_request(DEV_PORT,
	"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("DEV broken .esp returns 500", 500, d4[1])

-- Inject syntax error inside transpiled Euphoria expression -> verify .esp source mapping
io:write_file(base & "/pages/index.esp", "<h1>Line 1</h1>\n<p>Line 2</p>\n<%= 1 + ) %>", io:BINARY_MODE)
sequence d4b = http_request(DEV_PORT,
	"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("DEV eui syntax error returns 500", 500, d4b[1])
test_true("DEV eui error maps back to index.esp:3",
	match("ESP Error at " & base & "/pages/index.esp:3", d4b[3]) > 0)

io:write_file(base & "/pages/index.esp", "RECOVERED", io:BINARY_MODE)
sequence d5 = http_request(DEV_PORT,
	"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
test_equal("DEV recovered .esp returns 200", 200, d5[1])
test_equal("DEV recovered body", "RECOVERED", d5[3])

esp_stop(dsrv)
thread_join(dtid)
test_equal("DEV stopped cleanly", 0, esp_server_is_running(dsrv))

test_report()
