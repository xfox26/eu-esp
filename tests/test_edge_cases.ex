include std/unittest.e
include std/socket.e
include std/thread.e
include std/map.e
include std/io.e
include std/filesys.e
include std/text.e
include std/convert.e
include std/error.e

include ext/esp/server.e

constant TEST_HOST = "127.0.0.1"
constant EDGE_PORT = 18971

sequence base = "tmp/test_edge"
filesys:create_directory(base & "/pages/sub", 448, 1)
filesys:create_directory(base & "/public/sub", 448, 1)
filesys:create_directory(base & "/uploads_tmp", 448, 1)
filesys:create_directory(base & "/uploads_saved", 448, 1)

-- ============================================================================
-- Helper: raw TCP send/receive
-- ============================================================================

function raw_http(integer port, sequence payload)
	object sock = sockets:create(sockets:AF_INET, sockets:SOCK_STREAM, 0)
	if atom(sock) then
		return {0, map:new(), ""}
	end if
	if sockets:connect(sock, TEST_HOST, port) != sockets:OK then
		sockets:close(sock)
		return {0, map:new(), ""}
	end if

	integer sent = 0
	while sent < length(payload) do
		integer n = sockets:send(sock, payload[sent + 1 .. $])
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
				status = floor(convert:to_number(code_str))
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

function count_dir_files(sequence dir_path)
	object entries = filesys:dir(dir_path)
	if atom(entries) then
		return 0
	end if
	integer cnt = 0
	for i = 1 to length(entries) do
		sequence nm = entries[i][filesys:D_NAME]
		if not equal(nm, ".") and not equal(nm, "..") then
			cnt += 1
		end if
	end for
	return cnt
end function

-- ============================================================================
-- 1. Compiler edge cases
-- ============================================================================

io:write_file(base & "/pages/empty.esp", "", io:BINARY_MODE)
io:write_file(base & "/pages/html_only.esp", "<h1>Only HTML\r\nLine 2</h1>", io:BINARY_MODE)
io:write_file(base & "/pages/code_only.esp", "<% res_write(\"code-only\") %>", io:BINARY_MODE)
io:write_file(base & "/pages/comments.esp",
	"<% -- %> not closing\n /* %> still comment */\n sequence s1 = \"%>\" sequence s2 = `%>` %><%= s1 & s2 %>",
	io:BINARY_MODE)
io:write_file(base & "/pages/self.esp", "<%@ include \"self.esp\" %>", io:BINARY_MODE)
io:write_file(base & "/pages/c1.esp", "<%@ include \"c2.esp\" %>", io:BINARY_MODE)
io:write_file(base & "/pages/c2.esp", "<%@ include \"c3.esp\" %>", io:BINARY_MODE)
io:write_file(base & "/pages/c3.esp", "<%@ include \"c1.esp\" %>", io:BINARY_MODE)
io:write_file(base & "/pages/empty_expr.esp", "<%=   %>", io:BINARY_MODE)
io:write_file(base & "/pages/bad_dir.esp", "<%@ unknown \"x\" %>", io:BINARY_MODE)

test_equal("compiler empty.esp", 1, esp_transpile_file(base & "/pages/empty.esp", base & "/empty.e"))
test_equal("compiler html_only.esp", 1, esp_transpile_file(base & "/pages/html_only.esp", base & "/html_only.e"))
test_equal("compiler code_only.esp", 1, esp_transpile_file(base & "/pages/code_only.esp", base & "/code_only.e"))
test_equal("compiler comments + strings with %>", 1, esp_transpile_file(base & "/pages/comments.esp", base & "/comments.e"))
test_equal("compiler self circular include rejected", 0, esp_transpile_file(base & "/pages/self.esp", base & "/self.e"))
test_equal("compiler 3-node circular include rejected", 0, esp_transpile_file(base & "/pages/c1.esp", base & "/c1.e"))
test_equal("compiler empty <%= %> rejected", 0, esp_transpile_file(base & "/pages/empty_expr.esp", base & "/ee.e"))
test_equal("compiler unknown directive rejected", 0, esp_transpile_file(base & "/pages/bad_dir.esp", base & "/bd.e"))

-- ============================================================================
-- 2. Overlay edge cases
-- ============================================================================

sequence ov_stub = base & "/ov_stub"
io:write_file(ov_stub, "BIN", io:BINARY_MODE)
io:write_file(base & "/public/zero.bin", "", io:BINARY_MODE)
io:write_file(base & "/public/sub/hello world.txt", "hi space", io:BINARY_MODE)
test_equal("overlay pack with 0-byte & spaces", 1, esp_overlay_pack(ov_stub, base & "/public"))
test_equal("overlay load", 1, esp_overlay_load(ov_stub))
map:map ov_z = esp_overlay_read("/zero.bin")
test_equal("overlay 0-byte size", 0, map:get(ov_z, "size", -1))
map:map ov_sp = esp_overlay_read("/sub/hello world.txt")
test_equal("overlay space filename", "hi space", map:get(ov_sp, "bytes", ""))
esp_overlay_unload()

-- Corrupt offset / index_size variations
sequence ov_bad1 = base & "/ov_bad1"
io:write_file(ov_bad1, "XYZESP1" & {0,0,0,0,0,0,0,0} & {99,0,0,0}, io:BINARY_MODE)
test_equal("overlay corrupt index_size rejected", 0, esp_overlay_load(ov_bad1))

sequence ov_bad2 = base & "/ov_bad2"
io:write_file(ov_bad2, "TOO_SHORT", io:BINARY_MODE)
test_equal("overlay smaller than footer rejected", 0, esp_overlay_load(ov_bad2))

-- ============================================================================
-- 3. Known edge case: res_json(small_int) vs live std/map handle collision
-- ============================================================================
esp_ctx_reset()
-- Allocate map handles so slots 1..N exist in eumem:ram_space
map:map live_m = map:new()
map:put(live_m, "k", "v")
res_json(1)
map:map rj1 = esp_ctx_get_response()
test_equal("res_json(1) does not leak std/map internal table", "1", map:get(rj1, "body", ""))
-- Verify small_int 0 never collides (map handles are >= 1)
res_json(0)
map:map rj0 = esp_ctx_get_response()
test_equal("res_json(0) is numeric 0", "0", map:get(rj0, "body", ""))
-- Verify large int does not collide
res_json(999999)
map:map rjbig = esp_ctx_get_response()
test_equal("res_json(999999) is numeric", "999999", map:get(rjbig, "body", ""))

-- ============================================================================
-- 4. Multipart edge cases
-- ============================================================================

sequence mb = "EDGEB"
sequence mp_zero =
	"--" & mb & "\r\n" &
	"Content-Disposition: form-data; name=\"f\"; filename=\"empty.txt\"\r\n\r\n" &
	"\r\n--" & mb & "--\r\n"
map:map mz = esp_parse_multipart("multipart/form-data; boundary=" & mb, mp_zero, 100, base & "/uploads_tmp")
test_equal("multipart 0-byte file accepted", 1, map:get(mz, "ok", 0))
sequence mz_files = map:get(map:get(mz, "files", map:new()), "f", {})
test_equal("multipart 0-byte file size", 0, map:get(mz_files[1], "size", -1))
esp_multipart_cleanup_paths(map:get(mz, "tmp_paths", {}))

sequence mp_dots =
	"--" & mb & "\r\n" &
	"Content-Disposition: form-data; name=\"f\"; filename=\"../../\"\r\n\r\n" &
	"data\r\n--" & mb & "--\r\n"
map:map md = esp_parse_multipart("multipart/form-data; boundary=" & mb, mp_dots, 100, base & "/uploads_tmp")
test_equal("multipart dot-slash filename sanitized empty", 1, map:get(md, "ok", 0))
sequence md_files = map:get(map:get(md, "files", map:new()), "f", {})
test_equal("multipart ../../ filename becomes empty string", "", map:get(md_files[1], "filename", "x"))
esp_multipart_cleanup_paths(map:get(md, "tmp_paths", {}))

-- ============================================================================
-- 5. HTTP/1.1 protocol, context leakage, upload crash cleanup & storm
-- ============================================================================

procedure h_echo_hdr()
	res_header("X-Req-Path", req_path())
	res_write("val=" & req_header("x-colon", "") & "|q=" & req_query("a", "") & "|e=" & req_query("empty", "DEF"))
end procedure

procedure h_set_leak_marker()
	res_status(201)
	res_header("X-Leak", "SHOULD-NOT-LEAK")
	res_cookie("leak", "1")
	res_write("marker")
	res_end()
	res_write("ignored")
end procedure

procedure h_clean_check()
	res_write("clean")
end procedure

procedure h_upload_crash()
	-- Must clean up uploaded tmp_path even when handler crashes!
	crash("upload handler crashed")
end procedure

procedure h_upload_ok()
	if not req_has_file("f") then
		res_status(400)
		res_write("no file")
		return
	end if
	map:map fi = req_file("f")
	sequence safe = esp_safe_filename(map:get(fi, "filename", ""))
	if length(safe) = 0 then
		safe = "fallback.bin"
	end if
	req_file_save(fi, base & "/uploads_saved/" & safe)
	res_write("ok:" & safe)
end procedure

procedure h_race_inc()
	app_inc("first_race", 1)
	res_write("inc")
end procedure

procedure h_sess_set_key()
	sequence k = req_query("k", "")
	sequence v = req_query("v", "")
	session_set(k, v)
	res_write("set")
end procedure

procedure h_sess_get_pair()
	res_write(session_get("k1", "") & ":" & session_get("k2", ""))
end procedure

map:map cfg = map:new()
map:put(cfg, "host", TEST_HOST)
map:put(cfg, "port", EDGE_PORT)
map:put(cfg, "workers", 4)
map:put(cfg, "mode", ESP_PROD)
map:put(cfg, "static_dir", base & "/public")
map:put(cfg, "max_body_bytes", 1024)
map:put(cfg, "max_upload_bytes", 512)
map:put(cfg, "upload_tmp_dir", base & "/uploads_tmp")

integer srv = esp_create(cfg)
esp_route(srv, "GET", "/echo", routine_id("h_echo_hdr"))
esp_route(srv, "GET", "/leak", routine_id("h_set_leak_marker"))
esp_route(srv, "GET", "/clean", routine_id("h_clean_check"))
esp_route(srv, "POST", "/upload-crash", routine_id("h_upload_crash"))
esp_route(srv, "POST", "/upload-ok", routine_id("h_upload_ok"))
esp_route(srv, "GET", "/race-inc", routine_id("h_race_inc"))
esp_route(srv, "GET", "/sess-set", routine_id("h_sess_set_key"))
esp_route(srv, "GET", "/sess-get", routine_id("h_sess_get_pair"))

procedure run_edge_srv(integer s)
	esp_start(s)
end procedure

atom stid = thread_create(routine_id("run_edge_srv"), {srv}, 1)
for i = 1 to 100 do
	if esp_server_is_running(srv) then exit end if
	thread_sleep(0.02)
end for

-- Malformed request line -> 400
sequence er1 = raw_http(EDGE_PORT, "GARBAGE\r\n\r\n")
test_equal("malformed request line -> 400", 400, er1[1])

-- Invalid Content-Length -> 400
sequence er2 = raw_http(EDGE_PORT, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: abc\r\n\r\n")
test_equal("invalid Content-Length -> 400", 400, er2[1])

-- Content-Length > max_body_bytes -> 413
sequence er3 = raw_http(EDGE_PORT, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 2048\r\n\r\n")
test_equal("oversized body -> 413", 413, er3[1])

-- Oversized headers (> 64 KiB) -> 431
sequence big_hdr = "GET /echo HTTP/1.1\r\nX-Big: " & repeat('A', 70000) & "\r\n\r\n"
sequence er4 = raw_http(EDGE_PORT, big_hdr)
test_equal("oversized headers -> 431", 431, er4[1])

-- Header containing ':' + empty query value + repeated query key + invalid %ZZ
sequence er5 = raw_http(EDGE_PORT, "GET /echo?a=1&a=2&empty=&bad=%ZZ HTTP/1.1\r\nHost: x\r\nX-Colon: a:b:c\r\n\r\n")
test_equal("colon header + query edge status", 200, er5[1])
test_equal("colon header + query edge body", "val=a:b:c|q=2|e=", er5[3])

-- NUL byte path traversal blocked
sequence er6 = raw_http(EDGE_PORT, "GET /sub/hello%00.txt HTTP/1.1\r\nHost: x\r\n\r\n")
test_equal("NUL byte path blocked -> 404", 404, er6[1])

-- Backslash traversal blocked
sequence er7 = raw_http(EDGE_PORT, "GET /..%5c..%5cetc%5cpasswd HTTP/1.1\r\nHost: x\r\n\r\n")
test_equal("backslash traversal blocked -> 404", 404, er7[1])

-- Context leakage check across requests
sequence lk1 = raw_http(EDGE_PORT, "GET /leak HTTP/1.1\r\nHost: x\r\n\r\n")
test_equal("leak endpoint status 201", 201, lk1[1])
test_equal("leak endpoint ignores post-end write", "marker", lk1[3])
for i = 1 to 12 do
	sequence lk2 = raw_http(EDGE_PORT, "GET /clean HTTP/1.1\r\nHost: x\r\n\r\n")
	test_equal(sprintf("clean req %d status 200", i), 200, lk2[1])
	test_equal(sprintf("clean req %d no X-Leak header", i), "", map:get(lk2[2], "x-leak", ""))
	test_equal(sprintf("clean req %d no set-cookie", i), "", map:get(lk2[2], "set-cookie", ""))
end for

-- Upload cleanup even when handler crashes!
sequence uc_body =
	"--" & mb & "\r\n" &
	"Content-Disposition: form-data; name=\"f\"; filename=\"temp_crash.bin\"\r\n\r\n" &
	"should-be-deleted\r\n--" & mb & "--\r\n"
sequence uc_res = raw_http(EDGE_PORT,
	sprintf("POST /upload-crash HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data; boundary=%s\r\nContent-Length: %d\r\n\r\n",
	{mb, length(uc_body)}) & uc_body)
test_equal("upload crash returns 500", 500, uc_res[1])
test_equal("upload tmp cleaned after crash", 0, count_dir_files(base & "/uploads_tmp"))

-- Storm: 12 threads mixing /race-inc, /upload-ok, /upload-crash, /sub/hello world.txt
function storm_worker(integer wid)
	integer ok = 1
	for i = 1 to 5 do
		sequence r_inc = raw_http(EDGE_PORT, "GET /race-inc HTTP/1.1\r\nHost: x\r\n\r\n")
		if r_inc[1] != 200 then ok = 0 end if
		sequence r_st = raw_http(EDGE_PORT, "GET /sub/hello%20world.txt HTTP/1.1\r\nHost: x\r\n\r\n")
		if r_st[1] != 200 then ok = 0 end if
		sequence u_body =
			"--" & mb & "\r\n" &
			sprintf("Content-Disposition: form-data; name=\"f\"; filename=\"w%d_%d.bin\"\r\n\r\n", {wid, i}) &
			"storm-data\r\n--" & mb & "--\r\n"
		sequence r_up = raw_http(EDGE_PORT,
			sprintf("POST /upload-ok HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data; boundary=%s\r\nContent-Length: %d\r\n\r\n",
			{mb, length(u_body)}) & u_body)
		if r_up[1] != 200 then ok = 0 end if
	end for
	return ok
end function

constant STORM_T = 12
sequence stids = repeat(0, STORM_T)
for i = 1 to STORM_T do
	stids[i] = thread_create(routine_id("storm_worker"), {i}, 1)
end for
integer storm_ok = 1
for i = 1 to STORM_T do
	sequence jr = thread_join(stids[i])
	if jr[1] != JOIN_OK or jr[2] != 1 then
		storm_ok = 0
	end if
end for
test_equal("storm 12 threads all succeeded", 1, storm_ok)
test_equal("first-time app_inc race exact", STORM_T * 5, app_get("first_race", -1))
test_equal("storm zero orphan tmp files", 0, count_dir_files(base & "/uploads_tmp"))
test_equal("storm all 60 uploads saved uniquely", STORM_T * 5, count_dir_files(base & "/uploads_saved"))

-- Concurrent session_set on distinct keys under same ESP_SID
function sess_worker(integer which)
	sequence kv = "k1=v1"
	if which = 2 then kv = "k2=v2" end if
	sequence k = "k1"
	sequence v = "v1"
	if which = 2 then
		k = "k2"
		v = "v2"
	end if
	sequence r = raw_http(EDGE_PORT,
		sprintf("GET /sess-set?k=%s&v=%s HTTP/1.1\r\nHost: x\r\nCookie: ESP_SID=sharedsid123\r\n\r\n", {k, v}))
	return r[1] = 200
end function

atom sw1 = thread_create(routine_id("sess_worker"), {1}, 1)
atom sw2 = thread_create(routine_id("sess_worker"), {2}, 1)
thread_join(sw1)
thread_join(sw2)
sequence sg = raw_http(EDGE_PORT, "GET /sess-get HTTP/1.1\r\nHost: x\r\nCookie: ESP_SID=sharedsid123\r\n\r\n")
test_equal("concurrent session_set preserves both keys", "v1:v2", sg[3])

esp_stop(srv)
thread_join(stid)

test_report()
