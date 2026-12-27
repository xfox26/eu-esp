include std/unittest.e
include std/map.e
include std/io.e
include std/filesys.e
include std/thread.e

include ext/web/http.e

function find_hdr(sequence hdrs, sequence name)
	for i = 1 to length(hdrs) do
		if equal(hdrs[i][1], name) then
			return hdrs[i][2]
		end if
	end for
	return 0
end function

-- ============================================================================
-- 1. html_escape
-- ============================================================================
test_equal("html_escape plain text", "Hello World 123", html_escape("Hello World 123"))
test_equal("html_escape all 5 XSS chars",
	"&lt;script&gt;alert(&quot;x&quot; &amp; &#39;y&#39;)&lt;/script&gt;",
	html_escape("<script>alert(\"x\" & 'y')</script>"))
test_equal("html_escape integer", "42", html_escape(42))
test_equal("html_escape empty", "", html_escape(""))

-- ============================================================================
-- 2. url_encode / url_decode
-- ============================================================================
test_equal("url_encode unreserved", "abc-XYZ_012.~", url_encode("abc-XYZ_012.~"))
test_equal("url_encode spaces and symbols",
	"hello%20world%21%26a%3Db%2F%3F",
	url_encode("hello world!&a=b/?"))
test_equal("url_decode plus as space", "a b c", url_decode("a+b%20c"))
test_equal("url_decode utf8 round-trip",
	"ação & café 100%",
	url_decode(url_encode("ação & café 100%")))
test_equal("url_decode invalid percent preserved", "100%ZZ%", url_decode("100%ZZ%"))
test_equal("url_decode lowercase hex", "<>", url_decode("%3c%3e"))

-- ============================================================================
-- 3. web_safe_filename
-- ============================================================================
test_equal("safe_filename unix traversal", "passwd", web_safe_filename("../../etc/passwd"))
test_equal("safe_filename windows traversal", "cmd.exe", web_safe_filename("..\\..\\windows\\system32\\cmd.exe"))
test_equal("safe_filename windows drive path", "report.pdf", web_safe_filename("C:\\Users\\bob\\report.pdf"))
test_equal("safe_filename invalid chars", "a_b_c_d_e_f_g.txt", web_safe_filename("a<b>c:d\"e|f?g.txt"))
test_equal("safe_filename nul byte", "evil_.txt", web_safe_filename("evil\0.txt"))
test_equal("safe_filename dots only", "", web_safe_filename(".."))
test_equal("safe_filename single dot", "", web_safe_filename("."))
test_equal("safe_filename trailing slash", "", web_safe_filename("../../"))
test_equal("safe_filename empty", "", web_safe_filename(""))
test_equal("safe_filename win reserved CON", "_CON.txt", web_safe_filename("CON.txt"))
test_equal("safe_filename win reserved nul", "_nul", web_safe_filename("nul"))
test_equal("safe_filename leading dots trimmed", "secret", web_safe_filename("...secret..."))
test_equal("safe_filename internal double dot", "a_b.txt", web_safe_filename("a..b.txt"))

sequence long_name = repeat('x', 250) & ".png"
sequence safe_long = web_safe_filename(long_name)
test_true("safe_filename max length enforced", length(safe_long) <= 200)
test_equal("safe_filename preserves extension", ".png", safe_long[$ - 3 .. $])

-- ============================================================================
-- 4. Request context & Response API
-- ============================================================================
map:map q = map:new()
map:put(q, "name", "<script>")
map:put(q, "shared", "from_query")

map:map f = map:new()
map:put(f, "email", "a@b.com")
map:put(f, "shared", "from_form")

map:map p = map:new()
map:put(p, "id", "99")
map:put(p, "shared", "from_param")

map:map h = map:new()
map:put(h, "User-Agent", "WEB-Test/1.0")
map:put(h, "X-Custom", "abc")

map:map ck = map:new()
map:put(ck, "theme", "dark")

map:map req = map:new()
map:put(req, "method", "post")
map:put(req, "path", "/items/99")
map:put(req, "query", q)
map:put(req, "form", f)
map:put(req, "params", p)
map:put(req, "headers", h)
map:put(req, "cookies", ck)
map:put(req, "body", "raw-body-data")
map:put(req, "ip", "10.0.0.5")

web_ctx_set_request(req)
test_equal("req_method upper", "POST", req_method())
test_equal("req_path", "/items/99", req_path())
test_equal("req_query hit", "<script>", req_query("name"))
test_equal("req_query default", "fallback", req_query("missing", "fallback"))
test_equal("req_form hit", "a@b.com", req_form("email"))
test_equal("req_param priority route>query>form", "from_param", req_param("shared"))
test_equal("req_param query fallback", "<script>", req_param("name"))
test_equal("req_param form fallback", "a@b.com", req_param("email"))
test_equal("req_header case-insensitive", "WEB-Test/1.0", req_header("user-agent"))
test_equal("req_header mixed case", "abc", req_header("x-CUSTOM"))
test_equal("req_cookie hit", "dark", req_cookie("theme"))
test_equal("req_body", "raw-body-data", req_body())
test_equal("req_ip", "10.0.0.5", req_ip())

-- Response building
res_write("hello ")
res_write_escaped("<b>&</b>")
res_writeln("!")
res_status(201)
res_header("X-Powered-By", "eu-web")
map:map copts = map:new()
map:put(copts, "path", "/app")
map:put(copts, "max_age", 3600)
map:put(copts, "http_only", 1)
map:put(copts, "secure", 1)
map:put(copts, "same_site", "Strict")
res_cookie("tok", "a b", copts)

map:map rsnap = web_ctx_get_response()
test_equal("res_status", 201, map:get(rsnap, "status", 0))
test_equal("res_body", "hello &lt;b&gt;&amp;&lt;/b&gt;!\n", map:get(rsnap, "body", ""))
test_equal("res_header", "eu-web", find_hdr(map:get(rsnap, "headers", {}), "X-Powered-By"))
test_equal("res_cookie",
	{"tok=a%20b; Path=/app; Max-Age=3600; SameSite=Strict; Secure; HttpOnly"},
	map:get(rsnap, "cookies", {}))

-- res_clear
res_clear()
rsnap = web_ctx_get_response()
test_equal("res_clear empties body", "", map:get(rsnap, "body", "x"))

-- res_json with map and raw json string and plain string
map:map jm = map:new()
map:put(jm, "ok", 1)
map:put(jm, "msg", "hi \"all\"")
res_json(jm, 200)
rsnap = web_ctx_get_response()
test_equal("res_json content-type", "application/json; charset=utf-8",
	find_hdr(map:get(rsnap, "headers", {}), "Content-Type"))
test_true("res_json map ok", match("\"ok\":1", map:get(rsnap, "body", "")) > 0)
test_true("res_json map escaped msg", match("\"msg\":\"hi \\\"all\\\"\"", map:get(rsnap, "body", "")) > 0)

res_json("{\"raw\":true}", 202)
rsnap = web_ctx_get_response()
test_equal("res_json raw status", 202, map:get(rsnap, "status", 0))
test_equal("res_json raw body", "{\"raw\":true}", map:get(rsnap, "body", ""))

res_json("plain text")
rsnap = web_ctx_get_response()
test_equal("res_json plain string quoted", "\"plain text\"", map:get(rsnap, "body", ""))

-- res_end stops subsequent writes
res_clear()
res_write("first")
res_end()
res_write("second")
res_writeln("third")
res_status(418)
rsnap = web_ctx_get_response()
test_equal("res_end preserves body", "first", map:get(rsnap, "body", ""))
test_equal("res_end preserves status", 200, map:get(rsnap, "status", 0))
test_equal("res_end flag", 1, web_ctx_is_ended())

-- res_redirect
web_ctx_reset()
res_redirect("/login", 303)
rsnap = web_ctx_get_response()
test_equal("res_redirect status", 303, map:get(rsnap, "status", 0))
test_equal("res_redirect location", "/login", find_hdr(map:get(rsnap, "headers", {}), "Location"))
test_equal("res_redirect ended", 1, web_ctx_is_ended())

-- ============================================================================
-- 5. Upload helpers & cleanup
-- ============================================================================
sequence tmp_dir = filesys:join_path({"tmp", "test_http_uploads"})
if not filesys:file_exists(tmp_dir) then
	filesys:create_directory(tmp_dir, 448, 1)
end if
sequence f1_tmp = filesys:join_path({tmp_dir, "up1.bin"})
sequence f2_tmp = filesys:join_path({tmp_dir, "up2.bin"})
sequence f1_dest = filesys:join_path({tmp_dir, "saved", "final1.bin"})
sequence bin_data = {0, 1, 2, 127, 128, 254, 255, 'A', 'Z'}
io:write_file(f1_tmp, bin_data, io:BINARY_MODE)
io:write_file(f2_tmp, "discard-me", io:BINARY_MODE)

map:map u1 = map:new()
map:put(u1, "filename", "sample.bin")
map:put(u1, "content_type", "application/octet-stream")
map:put(u1, "size", length(bin_data))
map:put(u1, "tmp_path", f1_tmp)

map:map u2 = map:new()
map:put(u2, "filename", "temp.txt")
map:put(u2, "content_type", "text/plain")
map:put(u2, "size", 10)
map:put(u2, "tmp_path", f2_tmp)

map:map uploads = map:new()
map:put(uploads, "doc", {u1, u2})

web_ctx_reset()
web_ctx_set_uploads(uploads)
test_equal("req_has_file true", 1, req_has_file("doc"))
test_equal("req_has_file false", 0, req_has_file("other"))
test_equal("req_file missing returns 0", 0, req_file("other"))
test_equal("req_files count", 2, length(req_files("doc")))
test_equal("req_file_bytes binary exact", bin_data, req_file_bytes(req_file("doc")))
test_equal("req_file_save succeeds", 1, req_file_save(u1, f1_dest))
test_equal("req_file_save second fails", 0, req_file_save(u1, f1_dest & ".2"))
test_equal("saved file exists with bytes", bin_data, io:read_file(f1_dest, io:BINARY_MODE))

web_ctx_cleanup_uploads()
test_equal("cleanup preserves saved file", 1, filesys:file_exists(f1_dest))
test_equal("cleanup removes unsaved tmp", 0, filesys:file_exists(f2_tmp))

-- Tidy test artifacts
filesys:delete_file(f1_dest)

-- ============================================================================
-- 6. Session isolation
-- ============================================================================
web_ctx_reset()
session_set("user", "alice")
session_set("role", "admin")
sequence sid1 = web_ctx_get_session_id()
test_true("session creates non-empty id", length(sid1) > 0)
rsnap = web_ctx_get_response()
sequence cks1 = map:get(rsnap, "cookies", {})
test_true("session emits WEB_SID cookie",
	length(cks1) = 1 and match("WEB_SID=" & sid1, cks1[1]) = 1)

web_ctx_reset()
test_equal("new empty context has no session", 0, session_get("user", 0))
session_set("user", "bob")
sequence sid2 = web_ctx_get_session_id()
test_true("different sessions get distinct ids", not equal(sid1, sid2))

web_ctx_reset()
web_ctx_set_session_id(sid1)
test_equal("session1 user intact", "alice", session_get("user"))
test_equal("session1 role intact", "admin", session_get("role"))
session_destroy()
test_equal("session1 destroyed", 0, session_get("user", 0))
rsnap = web_ctx_get_response()
sequence cks2 = map:get(rsnap, "cookies", {})
test_true("session destroy expires cookie",
	length(cks2) = 1 and match("Max-Age=0", cks2[1]) > 0)

-- ============================================================================
-- 7. App shared state & multi-thread atomic app_inc + thread context isolation
-- ============================================================================
app_set("app_name", "WEB-Test")
test_equal("app_get string", "WEB-Test", app_get("app_name"))
test_equal("app_get default", "none", app_get("unknown", "none"))

constant NUM_THREADS = 8
constant ITERS_PER_THREAD = 250

function inc_worker(integer iters)
	-- Verify per-thread request context isolation inside worker
	web_ctx_reset()
	res_write(sprintf("worker-%d", thread_self()))
	for i = 1 to iters do
		app_inc("hits", 1)
	end for
	return map:get(web_ctx_get_response(), "body", "")
end function

sequence tids = repeat(0, NUM_THREADS)
for i = 1 to NUM_THREADS do
	tids[i] = thread_create(routine_id("inc_worker"), {ITERS_PER_THREAD}, 1)
end for
integer all_ok = 1
for i = 1 to NUM_THREADS do
	sequence jr = thread_join(tids[i])
	if jr[1] != JOIN_OK then
		all_ok = 0
	end if
end for
test_equal("all worker threads succeeded", 1, all_ok)
test_equal("atomic app_inc exact total", NUM_THREADS * ITERS_PER_THREAD, app_get("hits", -1))

app_set("hits", 10)
test_equal("app_set resets counter handle", 10, app_get("hits", -1))
test_equal("app_inc delta works after reset", 15, app_inc("hits", 5))
app_set("hits", "now-a-string")
test_equal("app_set counter->string works", "now-a-string", app_get("hits", ""))

test_report()
