include std/unittest.e
include std/io.e
include std/filesys.e

include ext/web/compiler.e

sequence base = filesys:join_path({"tmp", "test_compiler"})
if not filesys:file_exists(filesys:join_path({base, "pages", "partials"})) then
	filesys:create_directory(filesys:join_path({base, "pages", "partials"}), 448, 1)
end if
if not filesys:file_exists(filesys:join_path({base, "out"})) then
	filesys:create_directory(filesys:join_path({base, "out"}), 448, 1)
end if

-- Write fixtures
io:write_file(base & "/pages/partials/header.eup",
	"<header>Title: <%= req_query(\"t\", \"default\") %></header>\n",
	io:BINARY_MODE)

io:write_file(base & "/pages/partials/footer.eup",
	"<footer><% sequence ftag = \"%>\" %><%= ftag %> Bye</footer>\n",
	io:BINARY_MODE)

io:write_file(base & "/pages/index.eup",
	"<%@ include \"partials/header.eup\" %>\n" &
	"<p class=\"msg\">Path: C:\\web\\\"test\"</p>\n" &
	"<% sequence raw_html = \"<b>bold</b>\" %>\n" &
	"<div id=\"esc\"><%= req_query(\"q\", \"\") %></div>\n" &
	"<div id=\"raw\"><%== raw_html %></div>\n" &
	"<% if equal(req_query(\"x\", \"0\"), \"1\") then %><span>X=1</span><% end if %>\n" &
	"<%@ include \"partials/footer.eup\" %>\n",
	io:BINARY_MODE)

io:write_file(base & "/pages/upload.eup",
	"<h1>Upload <%= req_method() %></h1>\n",
	io:BINARY_MODE)

-- Circular include fixtures
io:write_file(base & "/pages/cycle_a.eup",
	"A <%@ include \"cycle_b.eup\" %>",
	io:BINARY_MODE)
io:write_file(base & "/pages/cycle_b.eup",
	"B <%@ include \"cycle_a.eup\" %>",
	io:BINARY_MODE)

-- Unclosed tag fixture
io:write_file(base & "/pages/unclosed.eup",
	"<p>Hello <% integer x = 1",
	io:BINARY_MODE)

-- Missing include fixture
io:write_file(base & "/pages/missing_inc.eup",
	"<%@ include \"does_not_exist.eup\" %>",
	io:BINARY_MODE)

-- 1. Single-file transpilation & source markers
sequence out_e = base & "/out/index.e"
test_equal("transpile index.eup succeeds", 1, web_transpile_file(base & "/pages/index.eup", out_e))
sequence gen = io:read_file(out_e, io:BINARY_MODE)
sequence base_fwd = base
for i = 1 to length(base_fwd) do
	if base_fwd[i] = '\\' then base_fwd[i] = '/' end if
end for
test_true("contains @eup line marker", match("-- @eup:" & base_fwd & "/pages/index.eup:1", gen) > 0)
test_true("contains begin-include marker", match("-- @eup:begin-include:partials/header.eup", gen) > 0)
test_true("contains escaped res_write_escaped", match("res_write_escaped(req_query(\"q\", \"\"))", gen) > 0)
test_true("contains raw res_write(raw_html)", match("res_write(raw_html)", gen) > 0)
test_true("escapes backslash and quote in HTML", match("C:\\\\web\\\\\\\"test\\\"", gen) > 0)
test_true("handles %> inside Euphoria string literal", match("sequence ftag = \"%>\"", gen) > 0)

-- 2. Includes tracking
sequence incs = web_get_includes(base & "/pages/index.eup")
test_equal("get_includes count", 2, length(incs))

-- 3. Error cases: circular, unclosed, missing include
test_equal("circular include rejected", 0, web_transpile_file(base & "/pages/cycle_a.eup", base & "/out/cycle.e"))
test_true("circular include error message", match("circular include", web_compiler_last_error()) > 0)

test_equal("unclosed tag rejected", 0, web_transpile_file(base & "/pages/unclosed.eup", base & "/out/unclosed.e"))
test_true("unclosed tag error message", match("unclosed", web_compiler_last_error()) > 0)

test_equal("missing include rejected", 0, web_transpile_file(base & "/pages/missing_inc.eup", base & "/out/missing.e"))
test_true("missing include error message", match("not found", web_compiler_last_error()) > 0)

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
	"include ext/web/http.e\n" &
	"include " & out_e_fwd & "\n" &
	"map:map q = map:new()\n" &
	"map:put(q, \"t\", \"<Home>\")\n" &
	"map:put(q, \"q\", \"<script>alert('x')</script>\")\n" &
	"map:put(q, \"x\", \"1\")\n" &
	"map:map req = map:new()\n" &
	"map:put(req, \"query\", q)\n" &
	"web_ctx_set_request(req)\n" &
	"web_page_index()\n" &
	"map:map res = web_ctx_get_response()\n" &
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
test_true("runtime HTML backslash/quote intact", match("C:\\web\\\"test\"", html) > 0)

-- 5. web_build_project generates routes_gen.e (skipping partials/)
-- Remove broken fixtures before building project
filesys:delete_file(base & "/pages/cycle_a.eup")
filesys:delete_file(base & "/pages/cycle_b.eup")
filesys:delete_file(base & "/pages/unclosed.eup")
filesys:delete_file(base & "/pages/missing_inc.eup")

sequence proj_out = base & "/proj_out"
test_equal("web_build_project succeeds", 1, web_build_project(base & "/pages", proj_out))
test_equal("routes_gen.e created", 1, filesys:file_exists(proj_out & "/routes_gen.e"))
sequence rgen = io:read_file(proj_out & "/routes_gen.e", io:BINARY_MODE)
test_true("routes_gen exports web_get_embedded_routes",
	match("public function web_get_embedded_routes()", rgen) > 0)
test_true("routes_gen registers /", match("{\"*\", \"/\", routine_id(\"web_page_index\")}", rgen) > 0)
test_true("routes_gen registers /upload", match("{\"*\", \"/upload\", routine_id(\"web_page_upload\")}", rgen) > 0)
test_true("routes_gen skips partials/", match("partials", rgen) = 0)

-- 6. web_tokenize_eup() contract tests
-- 6a. All 4 tag kinds, exact 1-based byte offsets, and (line, col) with LF
sequence src_lf =
	"<%@ include \"partials/a.eup\" %>\n" &
	"<% integer x = 1 %>\n" &
	"<p><%= x %></p>\n" &
	"<div><%== html %></div>"
sequence tok_lf = web_tokenize_eup(src_lf, "lf.eup")
test_equal("tokenize LF ok", 1, tok_lf[1])
test_equal("tokenize LF error empty", "", tok_lf[3])
sequence toks = tok_lf[2]
test_equal("tokenize LF count", 4, length(toks))

-- Token 1: <%@ include "partials/a.eup" %>
sequence t1 = toks[1]
test_equal("t1 kind directive", EUP_TAG_DIRECTIVE, t1[EUP_TOK_KIND])
test_equal("t1 open_pos", 1, t1[EUP_TOK_OPEN_POS])
test_equal("t1 body_start", 4, t1[EUP_TOK_BODY_START])
test_equal("t1 body_end", 29, t1[EUP_TOK_BODY_END])
test_equal("t1 close_pos", 30, t1[EUP_TOK_CLOSE_POS])
test_equal("t1 start_line", 1, t1[EUP_TOK_START_LINE])
test_equal("t1 start_col", 4, t1[EUP_TOK_START_COL])
test_equal("t1 end_line", 1, t1[EUP_TOK_END_LINE])
test_equal("t1 end_col", 30, t1[EUP_TOK_END_COL])
test_equal("t1 inner", " include \"partials/a.eup\" ", t1[EUP_TOK_INNER])
sequence t1_ex = t1[EUP_TOK_EXTRA]
test_equal("t1 extra ok", 1, t1_ex[1])
test_equal("t1 extra path", "partials/a.eup", t1_ex[2])
test_equal("t1 extra path span matches raw", "partials/a.eup", src_lf[t1_ex[3] .. t1_ex[4]])

-- Token 2: <% integer x = 1 %> on line 2
sequence t2 = toks[2]
test_equal("t2 kind code", EUP_TAG_CODE, t2[EUP_TOK_KIND])
test_equal("t2 start_line", 2, t2[EUP_TOK_START_LINE])
test_equal("t2 start_col", 3, t2[EUP_TOK_START_COL])
test_equal("t2 end_line", 2, t2[EUP_TOK_END_LINE])
test_equal("t2 end_col", 18, t2[EUP_TOK_END_COL])
test_equal("t2 inner", " integer x = 1 ", t2[EUP_TOK_INNER])
test_equal("t2 inner matches raw slice", t2[EUP_TOK_INNER], src_lf[t2[EUP_TOK_BODY_START] .. t2[EUP_TOK_BODY_END]])
test_equal("t2 open delimiter", "<%", src_lf[t2[EUP_TOK_OPEN_POS] .. t2[EUP_TOK_OPEN_POS] + 1])
test_equal("t2 close delimiter", "%>", src_lf[t2[EUP_TOK_CLOSE_POS] .. t2[EUP_TOK_CLOSE_POS] + 1])
test_equal("t2 extra empty", {}, t2[EUP_TOK_EXTRA])

-- Token 3: <%= x %> on line 3 after "<p>"
sequence t3 = toks[3]
test_equal("t3 kind expr escaped", EUP_TAG_EXPR_ESCAPED, t3[EUP_TOK_KIND])
test_equal("t3 start_line", 3, t3[EUP_TOK_START_LINE])
test_equal("t3 start_col", 7, t3[EUP_TOK_START_COL])
test_equal("t3 end_line", 3, t3[EUP_TOK_END_LINE])
test_equal("t3 end_col", 10, t3[EUP_TOK_END_COL])
test_equal("t3 inner", " x ", t3[EUP_TOK_INNER])
test_equal("t3 extra empty", {}, t3[EUP_TOK_EXTRA])

-- Token 4: <%== html %> on line 4 after "<div>"
sequence t4 = toks[4]
test_equal("t4 kind expr raw", EUP_TAG_EXPR_RAW, t4[EUP_TOK_KIND])
test_equal("t4 start_line", 4, t4[EUP_TOK_START_LINE])
test_equal("t4 start_col", 10, t4[EUP_TOK_START_COL])
test_equal("t4 end_line", 4, t4[EUP_TOK_END_LINE])
test_equal("t4 end_col", 16, t4[EUP_TOK_END_COL])
test_equal("t4 inner", " html ", t4[EUP_TOK_INNER])
test_equal("t4 extra empty", {}, t4[EUP_TOK_EXTRA])

-- 6b. CRLF produces identical (line, col) coordinates and accurate byte offsets
sequence src_crlf =
	"<%@ include 'partials/b.eup' %>\r\n" &
	"<% integer y = 2\r\ny += 1 %>\r\n" &
	"<p><%= y %></p>"
sequence tok_crlf = web_tokenize_eup(src_crlf, "crlf.eup")
test_equal("tokenize CRLF ok", 1, tok_crlf[1])
sequence ctoks = tok_crlf[2]
test_equal("tokenize CRLF count", 3, length(ctoks))
-- Single-quoted directive span
sequence ct1_ex = ctoks[1][EUP_TOK_EXTRA]
test_equal("CRLF single-quote directive ok", 1, ct1_ex[1])
test_equal("CRLF single-quote directive path", "partials/b.eup", ct1_ex[2])
test_equal("CRLF single-quote path span matches raw", "partials/b.eup", src_crlf[ct1_ex[3] .. ct1_ex[4]])
-- Multiline CRLF code tag
sequence ct2 = ctoks[2]
test_equal("CRLF code start_line", 2, ct2[EUP_TOK_START_LINE])
test_equal("CRLF code start_col", 3, ct2[EUP_TOK_START_COL])
test_equal("CRLF code end_line", 3, ct2[EUP_TOK_END_LINE])
test_equal("CRLF code end_col", 8, ct2[EUP_TOK_END_COL])
test_equal("CRLF code slice exact", ct2[EUP_TOK_INNER], src_crlf[ct2[EUP_TOK_BODY_START] .. ct2[EUP_TOK_BODY_END]])
-- Line 4 after CRLF
sequence ct3 = ctoks[3]
test_equal("CRLF expr start_line", 4, ct3[EUP_TOK_START_LINE])
test_equal("CRLF expr start_col", 7, ct3[EUP_TOK_START_COL])
test_equal("CRLF expr end_line", 4, ct3[EUP_TOK_END_LINE])
test_equal("CRLF expr end_col", 10, ct3[EUP_TOK_END_COL])
test_equal("CRLF expr slice exact", " y ", src_crlf[ct3[EUP_TOK_BODY_START] .. ct3[EUP_TOK_BODY_END]])

-- 6c. %> inside Euphoria strings ("...", '...', `...`) and comments (--, /* */) does NOT close tag
sequence src_tricky =
	"<%\n" &
	"sequence s1 = \"%>\"\n" &
	"sequence s2 = \"escaped \\\" %>\"\n" &
	"integer ch = '%'\n" &
	"sequence s3 = `raw %> text`\n" &
	"-- line comment with %> inside\n" &
	"/* block comment\n" &
	"   with %> inside */\n" &
	"integer done = 1\n" &
	"%>"
sequence tok_tricky = web_tokenize_eup(src_tricky, "tricky.eup")
test_equal("tricky strings/comments ok", 1, tok_tricky[1])
test_equal("tricky single token", 1, length(tok_tricky[2]))
test_equal("tricky kind code", EUP_TAG_CODE, tok_tricky[2][1][EUP_TOK_KIND])
test_true("tricky body includes final statement", match("integer done = 1", tok_tricky[2][1][EUP_TOK_INNER]) > 0)

-- Also verify '%>' inside single-quoted literal doesn't prematurely close
sequence src_sq = "<% integer q = '%>' %>after"
sequence tok_sq = web_tokenize_eup(src_sq)
test_equal("single-quote %> ok", 1, tok_sq[1])
test_equal("single-quote %> single token", 1, length(tok_sq[2]))
test_equal("single-quote %> inner", " integer q = '%>' ", tok_sq[2][1][EUP_TOK_INNER])

-- 6d. Invalid directive still tokenizes with extra[1] = 0
sequence tok_baddir = web_tokenize_eup("<%@ unknown \"x\" %>")
test_equal("invalid directive tokenizes ok", 1, tok_baddir[1])
test_equal("invalid directive extra ok=0", 0, tok_baddir[2][1][EUP_TOK_EXTRA][1])
test_equal("invalid directive extra start=0", 0, tok_baddir[2][1][EUP_TOK_EXTRA][3])
test_equal("invalid directive extra end=0", 0, tok_baddir[2][1][EUP_TOK_EXTRA][4])

-- 6e. Empty tag body (<%%>) handled cleanly without slice error
sequence tok_empty = web_tokenize_eup("a<%%>b<%==%>c")
test_equal("empty tag ok", 1, tok_empty[1])
test_equal("empty tag count", 2, length(tok_empty[2]))
sequence et1 = tok_empty[2][1]
test_equal("empty code inner", "", et1[EUP_TOK_INNER])
test_true("empty code body_end < body_start", et1[EUP_TOK_BODY_END] < et1[EUP_TOK_BODY_START])
test_equal("empty code start_col == end_col", et1[EUP_TOK_START_COL], et1[EUP_TOK_END_COL])
sequence et2 = tok_empty[2][2]
test_equal("empty raw expr kind", EUP_TAG_EXPR_RAW, et2[EUP_TOK_KIND])
test_equal("empty raw expr inner", "", et2[EUP_TOK_INNER])
test_equal("empty raw expr start_col == end_col", et2[EUP_TOK_START_COL], et2[EUP_TOK_END_COL])

-- 6f. Unclosed tag returns ok=0, preserves tokens_so_far, formats error
sequence tok_unclosed = web_tokenize_eup("<%= a %>\nline2\n<% integer z = 1", "bad.eup")
test_equal("unclosed ok=0", 0, tok_unclosed[1])
test_equal("unclosed preserves tokens_so_far", 1, length(tok_unclosed[2]))
test_equal("unclosed first token preserved", " a ", tok_unclosed[2][1][EUP_TOK_INNER])
test_equal("unclosed error message exact", "unclosed <% tag at bad.eup:3", tok_unclosed[3])

-- Unclosed tag right at EOF
sequence tok_eof = web_tokenize_eup("<%")
test_equal("unclosed EOF ok=0", 0, tok_eof[1])
test_true("unclosed EOF error has unclosed", match("unclosed", tok_eof[3]) > 0)

-- 6g. Unsupported tags (<%-, <%#) and Euphoria comment (<%-- ...\n%>) tokenize as EUP_TAG_CODE
sequence tok_misc = web_tokenize_eup("<%-- comment\n%><%- a %><%# b %>")
test_equal("misc tags ok", 1, tok_misc[1])
test_equal("misc tags count", 3, length(tok_misc[2]))
test_equal("<%-- comment\\n%> is EUP_TAG_CODE", EUP_TAG_CODE, tok_misc[2][1][EUP_TOK_KIND])
test_equal("<%-- inner", "-- comment\n", tok_misc[2][1][EUP_TOK_INNER])
test_equal("<%- is EUP_TAG_CODE", EUP_TAG_CODE, tok_misc[2][2][EUP_TOK_KIND])
test_equal("<%- inner keeps dash", "- a ", tok_misc[2][2][EUP_TOK_INNER])
test_equal("<%# is EUP_TAG_CODE", EUP_TAG_CODE, tok_misc[2][3][EUP_TOK_KIND])
test_equal("<%# inner keeps hash", "# b ", tok_misc[2][3][EUP_TOK_INNER])

-- Single-line <%-- comment %> without newline is unclosed because -- consumes to EOL
sequence tok_cmt_noln = web_tokenize_eup("<%-- comment %>")
test_equal("single-line <%-- comment %> is unclosed", 0, tok_cmt_noln[1])

test_report()
