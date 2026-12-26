include std/unittest.e
include std/io.e
include std/filesys.e

include ext/esp/compiler.e

sequence base = filesys:join_path({"tmp", "test_compiler"})
if not filesys:file_exists(filesys:join_path({base, "pages", "partials"})) then
	filesys:create_directory(filesys:join_path({base, "pages", "partials"}), 448, 1)
end if
if not filesys:file_exists(filesys:join_path({base, "out"})) then
	filesys:create_directory(filesys:join_path({base, "out"}), 448, 1)
end if

-- Write fixtures
io:write_file(base & "/pages/partials/header.esp",
	"<header>Title: <%= req_query(\"t\", \"default\") %></header>\n",
	io:BINARY_MODE)

io:write_file(base & "/pages/partials/footer.esp",
	"<footer><% sequence ftag = \"%>\" %><%= ftag %> Bye</footer>\n",
	io:BINARY_MODE)

io:write_file(base & "/pages/index.esp",
	"<%@ include \"partials/header.esp\" %>\n" &
	"<p class=\"msg\">Path: C:\\esp\\\"test\"</p>\n" &
	"<% sequence raw_html = \"<b>bold</b>\" %>\n" &
	"<div id=\"esc\"><%= req_query(\"q\", \"\") %></div>\n" &
	"<div id=\"raw\"><%== raw_html %></div>\n" &
	"<% if equal(req_query(\"x\", \"0\"), \"1\") then %><span>X=1</span><% end if %>\n" &
	"<%@ include \"partials/footer.esp\" %>\n",
	io:BINARY_MODE)

io:write_file(base & "/pages/upload.esp",
	"<h1>Upload <%= req_method() %></h1>\n",
	io:BINARY_MODE)

-- Circular include fixtures
io:write_file(base & "/pages/cycle_a.esp",
	"A <%@ include \"cycle_b.esp\" %>",
	io:BINARY_MODE)
io:write_file(base & "/pages/cycle_b.esp",
	"B <%@ include \"cycle_a.esp\" %>",
	io:BINARY_MODE)

-- Unclosed tag fixture
io:write_file(base & "/pages/unclosed.esp",
	"<p>Hello <% integer x = 1",
	io:BINARY_MODE)

-- Missing include fixture
io:write_file(base & "/pages/missing_inc.esp",
	"<%@ include \"does_not_exist.esp\" %>",
	io:BINARY_MODE)

-- 1. Single-file transpilation & source markers
sequence out_e = base & "/out/index.e"
test_equal("transpile index.esp succeeds", 1, esp_transpile_file(base & "/pages/index.esp", out_e))
sequence gen = io:read_file(out_e, io:BINARY_MODE)
sequence base_fwd = base
for i = 1 to length(base_fwd) do
	if base_fwd[i] = '\\' then base_fwd[i] = '/' end if
end for
test_true("contains @esp line marker", match("-- @esp:" & base_fwd & "/pages/index.esp:1", gen) > 0)
test_true("contains begin-include marker", match("-- @esp:begin-include:partials/header.esp", gen) > 0)
test_true("contains escaped res_write_escaped", match("res_write_escaped(req_query(\"q\", \"\"))", gen) > 0)
test_true("contains raw res_write(raw_html)", match("res_write(raw_html)", gen) > 0)
test_true("escapes backslash and quote in HTML", match("C:\\\\esp\\\\\\\"test\\\"", gen) > 0)
test_true("handles %> inside Euphoria string literal", match("sequence ftag = \"%>\"", gen) > 0)

-- 2. Includes tracking
sequence incs = esp_get_includes(base & "/pages/index.esp")
test_equal("get_includes count", 2, length(incs))

-- 3. Error cases: circular, unclosed, missing include
test_equal("circular include rejected", 0, esp_transpile_file(base & "/pages/cycle_a.esp", base & "/out/cycle.e"))
test_true("circular include error message", match("circular include", esp_compiler_last_error()) > 0)

test_equal("unclosed tag rejected", 0, esp_transpile_file(base & "/pages/unclosed.esp", base & "/out/unclosed.e"))
test_true("unclosed tag error message", match("unclosed", esp_compiler_last_error()) > 0)

test_equal("missing include rejected", 0, esp_transpile_file(base & "/pages/missing_inc.esp", base & "/out/missing.e"))
test_true("missing include error message", match("not found", esp_compiler_last_error()) > 0)

-- 4. Runtime execution test of transpiled .e page via eui subprocess
sequence runner_path = base & "/out/run_index.ex"
sequence out_txt = base & "/out/run_output.html"
sequence out_e_fwd = out_e
for i = 1 to length(out_e_fwd) do
	if out_e_fwd[i] = '\\' then out_e_fwd[i] = '/' end if
end for
sequence out_txt_fwd = out_txt
for i = 1 to length(out_txt_fwd) do
	if out_txt_fwd[i] = '\\' then out_txt_fwd[i] = '/' end if
end for
sequence runner_code =
	"include std/map.e\n" &
	"include std/io.e\n" &
	"include ext/esp/http.e\n" &
	"include " & out_e_fwd & "\n" &
	"map:map q = map:new()\n" &
	"map:put(q, \"t\", \"<Home>\")\n" &
	"map:put(q, \"q\", \"<script>alert('x')</script>\")\n" &
	"map:put(q, \"x\", \"1\")\n" &
	"map:map req = map:new()\n" &
	"map:put(req, \"query\", q)\n" &
	"esp_ctx_set_request(req)\n" &
	"esp_page_index()\n" &
	"map:map res = esp_ctx_get_response()\n" &
	"io:write_file(\"" & out_txt_fwd & "\", map:get(res, \"body\", \"\"), io:BINARY_MODE)\n"
io:write_file(runner_path, runner_code, io:BINARY_MODE)

sequence eui_bin = "eui"
ifdef WINDOWS then
	eui_bin = "eui.exe"
elsedef
	if filesys:file_exists("/home/doug/threadEU/source/build-linux-x64/eui") then
		eui_bin = "/home/doug/threadEU/source/build-linux-x64/eui"
	end if
end ifdef
integer rc = system_exec(eui_bin & " -batch -i . " & runner_path, 2)
test_equal("transpiled page executes cleanly", 0, rc)
sequence html = io:read_file(out_txt, io:BINARY_MODE)
test_true("runtime <%= %> escapes header", match("<header>Title: &lt;Home&gt;</header>", html) > 0)
test_true("runtime <%= %> escapes XSS", match("&lt;script&gt;alert(&#39;x&#39;)&lt;/script&gt;", html) > 0)
test_true("runtime <%== %> emits raw HTML", match("<div id=\"raw\"><b>bold</b></div>", html) > 0)
test_true("runtime <% if %> conditional works", match("<span>X=1</span>", html) > 0)
test_true("runtime footer %> literal works", match("<footer>%&gt; Bye</footer>", html) > 0)
test_true("runtime HTML backslash/quote intact", match("C:\\esp\\\"test\"", html) > 0)

-- 5. esp_build_project generates routes_gen.e (skipping partials/)
-- Remove broken fixtures before building project
filesys:delete_file(base & "/pages/cycle_a.esp")
filesys:delete_file(base & "/pages/cycle_b.esp")
filesys:delete_file(base & "/pages/unclosed.esp")
filesys:delete_file(base & "/pages/missing_inc.esp")

sequence proj_out = base & "/proj_out"
test_equal("esp_build_project succeeds", 1, esp_build_project(base & "/pages", proj_out))
test_equal("routes_gen.e created", 1, filesys:file_exists(proj_out & "/routes_gen.e"))
sequence rgen = io:read_file(proj_out & "/routes_gen.e", io:BINARY_MODE)
test_true("routes_gen exports esp_register_embedded_pages",
	match("public procedure esp_register_embedded_pages(integer srv)", rgen) > 0)
test_true("routes_gen registers /", match("esp_route(srv, \"*\", \"/\", routine_id(\"esp_page_index\"))", rgen) > 0)
test_true("routes_gen registers /upload", match("esp_route(srv, \"*\", \"/upload\", routine_id(\"esp_page_upload\"))", rgen) > 0)
test_true("routes_gen skips partials/", match("partials", rgen) = 0)

test_report()
