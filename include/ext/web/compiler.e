--**
-- `.eup` to `.e` template preprocessor and `routes_gen.e` generator.
--
-- Supported tags:
-- - `<% code %>` — raw Euphoria code emitted directly
-- - `<%= expr %>` — escaped HTML output via `res_write_escaped(expr)`
-- - `<%== expr %>` — raw unescaped output via `res_write(expr)`
-- - `<%@ include "relative/path.eup" %>` — static include with cycle detection

namespace web_compiler

include std/io.e
include std/filesys.e
include std/text.e

--** Tag kind constants returned by `web_tokenize_eup()`.
public constant
	EUP_TAG_CODE         = 1,  -- `<% code %>`
	EUP_TAG_EXPR_ESCAPED = 2,  -- `<%= expr %>`
	EUP_TAG_EXPR_RAW     = 3,  -- `<%== expr %>`
	EUP_TAG_DIRECTIVE    = 4   -- `<%@ directive %>`

--** Token tuple field indices returned by `web_tokenize_eup()`.
public constant
	EUP_TOK_KIND       = 1,  -- one of `EUP_TAG_*`
	EUP_TOK_OPEN_POS   = 2,  -- 1-based byte offset of `<` in `<%`
	EUP_TOK_BODY_START = 3,  -- 1-based byte offset of first char inside body
	EUP_TOK_BODY_END   = 4,  -- 1-based byte offset of last char inside body (may be < BODY_START if empty)
	EUP_TOK_CLOSE_POS  = 5,  -- 1-based byte offset of `%` in `%>`
	EUP_TOK_START_LINE = 6,  -- 1-based line of `BODY_START`
	EUP_TOK_START_COL  = 7,  -- 1-based column of `BODY_START`
	EUP_TOK_END_LINE   = 8,  -- 1-based line of position immediately after `BODY_END`
	EUP_TOK_END_COL    = 9,  -- 1-based column of position immediately after `BODY_END`
	EUP_TOK_INNER      = 10, -- raw body slice `raw[BODY_START .. BODY_END]`
	EUP_TOK_EXTRA      = 11  -- `{}` for code/expr; `{ok, path_or_err, path_start, path_end}` for `EUP_TAG_DIRECTIVE`

sequence g_last_error = ""

-- ============================================================================
-- Internal helpers
-- ============================================================================

function norm_slashes(sequence path)
	sequence out = path
	for i = 1 to length(out) do
		if out[i] = '\\' then
			out[i] = '/'
		end if
	end for
	return out
end function

function to_native_path(sequence path)
	sequence out = path
	ifdef WINDOWS then
		for i = 1 to length(out) do
			if out[i] = '/' then
				out[i] = '\\'
			end if
		end for
	elsedef
		for i = 1 to length(out) do
			if out[i] = '\\' then
				out[i] = '/'
			end if
		end for
	end ifdef
	return out
end function

function canon_key(sequence path)
	sequence cp = filesys:canonical_path(path)
	if length(cp) = 0 then
		cp = path
	end if
	cp = norm_slashes(cp)
	ifdef WINDOWS then
		cp = text:lower(cp)
	end ifdef
	return cp
end function

-- Advance 1-based `(line, col)` across `s[from_pos .. to_pos]`.
-- Increments `line` and resets `col = 1` on `\n`; ignores `\r` so LF and CRLF
-- inputs produce identical column coordinates on every line.
function advance_line_col(sequence s, integer from_pos, integer to_pos, integer line, integer col)
	integer lim = to_pos
	if lim > length(s) then
		lim = length(s)
	end if
	for k = from_pos to lim do
		integer c = s[k]
		if c = '\n' then
			line += 1
			col = 1
		elsif c != '\r' then
			col += 1
		end if
	end for
	return {line, col}
end function

function escape_eu_string(sequence s)
	sequence out = "\""
	for i = 1 to length(s) do
		integer c = s[i]
		switch c do
			case '\\' then
				out &= "\\\\"
			case '"' then
				out &= "\\\""
			case '\r' then
				out &= "\\r"
			case '\n' then
				out &= "\\n"
			case '\t' then
				out &= "\\t"
			case 0 then
				out &= "\\0"
			case else
				out = append(out, c)
		end switch
	end for
	out = append(out, '"')
	return out
end function

-- Find closing "%>" starting at `start_pos`, skipping Euphoria strings and comments.
function find_tag_end(sequence src, integer start_pos)
	integer n = length(src)
	integer i = start_pos
	integer in_quote = 0       -- 0, '"', '\'', or '`'
	integer in_line_cmt = 0
	integer in_block_cmt = 0

	while i <= n do
		integer c = src[i]

		if in_line_cmt then
			if c = '\n' then
				in_line_cmt = 0
			end if
			i += 1
		elsif in_block_cmt then
			if c = '*' and i < n and src[i + 1] = '/' then
				in_block_cmt = 0
				i += 2
			else
				i += 1
			end if
		elsif in_quote != 0 then
			if in_quote != '`' and c = '\\' and i < n then
				i += 2
			elsif c = in_quote then
				in_quote = 0
				i += 1
			else
				i += 1
			end if
		else
			if c = '%' and i < n and src[i + 1] = '>' then
				return i
			elsif c = '-' and i < n and src[i + 1] = '-' then
				in_line_cmt = 1
				i += 2
			elsif c = '/' and i < n and src[i + 1] = '*' then
				in_block_cmt = 1
				i += 2
			elsif c = '"' or c = '\'' or c = '`' then
				in_quote = c
				i += 1
			else
				i += 1
			end if
		end if
	end while

	return 0
end function

-- Parse `<%@ include "path" %>` (or single-quoted `'path'`) directive body (without `<%@` and `%>`).
-- Returns `{1, rel_path, rel_start_in_body, rel_end_in_body}` (1-based byte offsets inside `body`)
-- on a valid include directive, or `{0, error_msg, 0, 0}` on failure.
function parse_include_directive_ex(sequence body)
	sequence t_head = text:trim_head(body)
	integer lead = length(body) - length(t_head)
	sequence t = text:trim_tail(t_head)
	if length(t) < 7 or not equal(text:lower(t[1 .. 7]), "include") then
		return {0, "unsupported directive: " & t, 0, 0}
	end if
	if length(t) = 7 then
		return {0, "missing include path", 0, 0}
	end if
	integer sep = t[8]
	if sep != ' ' and sep != '\t' and sep != '\r' and sep != '\n' and sep != '"' and sep != '\'' then
		return {0, "unsupported directive: " & t, 0, 0}
	end if

	sequence after_kw = t[8 .. $]
	sequence rest_head = text:trim_head(after_kw)
	integer rest_lead = length(after_kw) - length(rest_head)
	sequence rest = text:trim_tail(rest_head)
	if length(rest) < 2 then
		return {0, "missing quoted include path", 0, 0}
	end if
	integer q = rest[1]
	if q != '"' and q != '\'' then
		return {0, "include path must be quoted", 0, 0}
	end if
	integer end_q = find(q, rest, 2)
	if end_q = 0 then
		return {0, "unterminated quote in include directive", 0, 0}
	end if
	sequence rel = rest[2 .. end_q - 1]
	if length(text:trim(rel)) = 0 then
		return {0, "empty include path", 0, 0}
	end if
	sequence trailing = text:trim(rest[end_q + 1 .. $])
	if length(trailing) > 0 then
		return {0, "unexpected text after include path: " & trailing, 0, 0}
	end if
	integer rest_pos = lead + 8 + rest_lead
	integer rel_start = rest_pos + 1
	integer rel_end = rest_pos + end_q - 2
	return {1, rel, rel_start, rel_end}
end function

-- Parse `<%@ include "path" %>` directive body (without `<%@` and `%>`).
-- Returns `{1, rel_path}` on valid include directive, or `{0, error_msg}`.
function parse_include_directive(sequence body)
	sequence res = parse_include_directive_ex(body)
	return {res[1], res[2]}
end function

-- Emit static HTML text chunk as `res_write("...")` statements with line markers.
function emit_html_chunk(sequence chunk, sequence display_file, integer start_line)
	if length(chunk) = 0 then
		return ""
	end if
	sequence out = ""
	integer n = length(chunk)
	integer i = 1
	integer line = start_line
	integer emitted_marker = 0

	while i <= n do
		integer nl = find('\n', chunk, i)
		sequence piece = ""
		if nl > 0 then
			piece = chunk[i .. nl]
			i = nl + 1
		else
			piece = chunk[i .. $]
			i = n + 1
		end if

		if not emitted_marker then
			out &= sprintf("-- @eup:%s:%d\n", {display_file, line})
			emitted_marker = 1
		end if
		out &= "res_write(" & escape_eu_string(piece) & ")\n"
		if nl > 0 then
			line += 1
		end if
	end while

	return out
end function

function make_slug(sequence rel_path)
	sequence s = norm_slashes(rel_path)
	-- Strip trailing ".eup"
	if length(s) >= 4 and equal(text:lower(s[$ - 3 .. $]), ".eup") then
		s = s[1 .. $ - 4]
	end if
	sequence out = ""
	for i = 1 to length(s) do
		integer c = s[i]
		if (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') then
			out = append(out, c)
		else
			out = append(out, '_')
		end if
	end for
	if length(out) = 0 then
		out = "index"
	end if
	if out[1] >= '0' and out[1] <= '9' then
		out = "p_" & out
	end if
	return out
end function

function rel_to_route_path(sequence rel_path)
	sequence s = norm_slashes(rel_path)
	while length(s) > 0 and s[1] = '/' do
		s = s[2 .. $]
	end while
	if length(s) >= 4 and equal(text:lower(s[$ - 3 .. $]), ".eup") then
		s = s[1 .. $ - 4]
	end if
	if equal(s, "index") or length(s) = 0 then
		return "/"
	end if
	if length(s) >= 6 and equal(s[$ - 5 .. $], "/index") then
		return "/" & s[1 .. $ - 6]
	end if
	return "/" & s
end function

function is_partial_rel(sequence rel_path)
	sequence s = norm_slashes(rel_path)
	while length(s) > 0 and s[1] = '/' do
		s = s[2 .. $]
	end while
	if length(s) >= 9 and equal(text:lower(s[1 .. 9]), "partials/") then
		return 1
	end if
	if match("/partials/", text:lower(s)) > 0 then
		return 1
	end if
	sequence fname = filesys:filename(s)
	if length(fname) > 0 and fname[1] = '_' then
		return 1
	end if
	return 0
end function

function find_in_stack(sequence stack, sequence key)
	for i = 1 to length(stack) do
		if equal(stack[i], key) then
			return i
		end if
	end for
	return 0
end function

function add_unique(sequence list, sequence item)
	for i = 1 to length(list) do
		if equal(list[i], item) then
			return list
		end if
	end for
	return append(list, item)
end function

--**
-- Tokenize `.eup` template source into exact tag spans without performing disk I/O.
--
-- Reuses `find_tag_end()`, which skips Euphoria string literals (`"..."`, `'...'`, `` `...` ``)
-- and comments (`--`, `/* */`) for code/expression tags, and literal `%>` for directive tags.
--
-- Line and column coordinates are 1-based; `\n` increments the line and resets column to 1,
-- while `\r` is ignored so LF and CRLF inputs produce identical column coordinates.
--
-- Returns `{1, tokens, ""}` on success, or `{0, tokens_so_far, error_msg}` on unclosed tag.
public function web_tokenize_eup(sequence raw, sequence display_file = "<memory>")
	sequence tokens = {}
	integer n = length(raw)
	integer i = 1
	integer line = 1
	integer col = 1

	while i <= n do
		integer open_pos = match("<%", raw, i)
		if open_pos = 0 then
			exit
		end if

		if open_pos > i then
			sequence lc = advance_line_col(raw, i, open_pos - 1, line, col)
			line = lc[1]
			col = lc[2]
		end if

		integer tag_line = line
		integer tag_kind = EUP_TAG_CODE
		integer delim_len = 2
		integer body_start = open_pos + 2

		if body_start <= n then
			integer ch = raw[body_start]
			if ch = '=' then
				if body_start + 1 <= n and raw[body_start + 1] = '=' then
					tag_kind = EUP_TAG_EXPR_RAW
					delim_len = 4
					body_start += 2
				else
					tag_kind = EUP_TAG_EXPR_ESCAPED
					delim_len = 3
					body_start += 1
				end if
			elsif ch = '@' then
				tag_kind = EUP_TAG_DIRECTIVE
				delim_len = 3
				body_start += 1
			end if
		end if

		integer start_line = tag_line
		integer start_col = col + delim_len

		integer close_pos = 0
		if body_start <= n then
			if tag_kind = EUP_TAG_DIRECTIVE then
				close_pos = match("%>", raw, body_start)
			else
				close_pos = find_tag_end(raw, body_start)
			end if
		end if

		if close_pos = 0 then
			return {0, tokens, sprintf("unclosed <%% tag at %s:%d", {display_file, tag_line})}
		end if

		integer body_end = close_pos - 1
		sequence inner = ""
		if body_end >= body_start then
			inner = raw[body_start .. body_end]
		end if

		sequence end_lc = advance_line_col(raw, body_start, body_end, start_line, start_col)
		integer end_line = end_lc[1]
		integer end_col = end_lc[2]

		sequence extra = {}
		if tag_kind = EUP_TAG_DIRECTIVE then
			sequence inc = parse_include_directive_ex(inner)
			if inc[1] = 1 then
				integer path_start = body_start + inc[3] - 1
				integer path_end = body_start + inc[4] - 1
				extra = {1, inc[2], path_start, path_end}
			else
				extra = {0, inc[2], 0, 0}
			end if
		end if

		tokens = append(tokens, {
			tag_kind,
			open_pos,
			body_start,
			body_end,
			close_pos,
			start_line,
			start_col,
			end_line,
			end_col,
			inner,
			extra
		})

		line = end_line
		col = end_col + 2
		i = close_pos + 2
	end while

	return {1, tokens, ""}
end function

-- Recursive preprocessor.
-- Returns `{1, body_code, includes}` or `{0, error_msg, includes}`.
function transpile_recursive(sequence eup_path, sequence stack, sequence includes)
	sequence key = canon_key(eup_path)
	if find_in_stack(stack, key) > 0 then
		return {0, "circular include detected: " & norm_slashes(eup_path), includes}
	end if

	if not filesys:file_exists(eup_path) then
		return {0, "file not found: " & norm_slashes(eup_path), includes}
	end if

	object raw = io:read_file(eup_path, io:BINARY_MODE)
	if atom(raw) then
		return {0, "unable to read file: " & norm_slashes(eup_path), includes}
	end if

	sequence next_stack = append(stack, key)
	sequence display_file = norm_slashes(eup_path)
	sequence base_dir = filesys:dirname(eup_path)

	sequence tok_res = web_tokenize_eup(raw, display_file)
	if tok_res[1] = 0 then
		return {0, tok_res[3], includes}
	end if
	sequence tokens = tok_res[2]

	sequence out = ""
	integer n = length(raw)
	integer prev_pos = 1
	integer line = 1

	for idx = 1 to length(tokens) do
		sequence tok = tokens[idx]
		integer open_pos = tok[EUP_TOK_OPEN_POS]
		integer close_pos = tok[EUP_TOK_CLOSE_POS]
		integer tag_line = tok[EUP_TOK_START_LINE]
		integer tag_kind = tok[EUP_TOK_KIND]
		sequence inner = tok[EUP_TOK_INNER]

		if open_pos > prev_pos then
			out &= emit_html_chunk(raw[prev_pos .. open_pos - 1], display_file, line)
		end if

		switch tag_kind do
			case EUP_TAG_CODE then
				-- Raw Euphoria code
				out &= sprintf("-- @eup:%s:%d\n", {display_file, tag_line})
				out &= inner
				if length(inner) = 0 or inner[$] != '\n' then
					out = append(out, '\n')
				end if

			case EUP_TAG_EXPR_ESCAPED then
				-- Escaped expression `<%= expr %>`
				sequence expr = text:trim(inner)
				if length(expr) = 0 then
					return {0, sprintf("empty <%%= expression at %s:%d", {display_file, tag_line}), includes}
				end if
				out &= sprintf("-- @eup:%s:%d\n", {display_file, tag_line})
				out &= "res_write_escaped(" & expr & ")\n"

			case EUP_TAG_EXPR_RAW then
				-- Raw unescaped expression `<%== expr %>`
				sequence expr = text:trim(inner)
				if length(expr) = 0 then
					return {0, sprintf("empty <%%== expression at %s:%d", {display_file, tag_line}), includes}
				end if
				out &= sprintf("-- @eup:%s:%d\n", {display_file, tag_line})
				out &= "res_write(" & expr & ")\n"

			case EUP_TAG_DIRECTIVE then
				-- Directive `<%@ include "rel/path.eup" %>`
				sequence inc = tok[EUP_TOK_EXTRA]
				if inc[1] = 0 then
					return {0, sprintf("%s at %s:%d", {inc[2], display_file, tag_line}), includes}
				end if
				sequence inc_rel = norm_slashes(inc[2])
				sequence inc_full = inc_rel
				if not filesys:absolute_path(inc_rel) and length(base_dir) > 0 then
					inc_full = norm_slashes(base_dir) & "/" & inc_rel
				end if
				includes = add_unique(includes, inc_full)
				sequence sub = transpile_recursive(inc_full, next_stack, includes)
				includes = sub[3]
				if sub[1] = 0 then
					return {0, sub[2], includes}
				end if
				out &= sprintf("-- @eup:begin-include:%s\n", {inc_rel})
				out &= sub[2]
				out &= sprintf("-- @eup:end-include:%s\n", {inc_rel})
		end switch

		line = tok[EUP_TOK_END_LINE]
		prev_pos = close_pos + 2
	end for

	if prev_pos <= n then
		out &= emit_html_chunk(raw[prev_pos .. $], display_file, line)
	end if

	return {1, out, includes}
end function

-- Recursively collect all `.eup` files under `root_dir`.
-- Returns list of `{rel_path, full_path}`.
function collect_eup_files(sequence root_dir, sequence rel_prefix)
	sequence results = {}
	object entries = filesys:dir(root_dir)
	if atom(entries) then
		return results
	end if
	for i = 1 to length(entries) do
		sequence de = entries[i]
		sequence name = de[filesys:D_NAME]
		if equal(name, ".") or equal(name, "..") then
			continue
		end if
		sequence full = norm_slashes(root_dir) & "/" & name
		sequence rel = name
		if length(rel_prefix) > 0 then
			rel = rel_prefix & "/" & name
		end if
		sequence attrs = de[filesys:D_ATTRIBUTES]
		if find('d', attrs) > 0 then
			results &= collect_eup_files(full, rel)
		elsif length(name) >= 4 and equal(text:lower(name[$ - 3 .. $]), ".eup") then
			results = append(results, {rel, full})
		end if
	end for
	return results
end function

-- Simple bubble/insertion sort by rel_path for deterministic routes_gen.e output.
function sort_entries(sequence list)
	sequence out = list
	for i = 2 to length(out) do
		sequence item = out[i]
		integer j = i - 1
		while j >= 1 and compare(out[j][1], item[1]) > 0 do
			out[j + 1] = out[j]
			j -= 1
		end while
		out[j + 1] = item
	end for
	return out
end function

-- ============================================================================
-- Public API
-- ============================================================================

--**
-- Return the last error message recorded by the compiler.
public function web_compiler_last_error()
	return g_last_error
end function

--**
-- Transpile an `.eup` file to Euphoria body code and collect transitive includes.
-- Returns `{1, body_code, includes}` on success, or `{0, error_msg, includes}` on failure.
public function web_transpile_source(sequence eup_path)
	g_last_error = ""
	sequence res = transpile_recursive(eup_path, {}, {})
	if res[1] = 0 then
		g_last_error = res[2]
	end if
	return res
end function

-- Check if a trimmed line is a Euphoria `include ...` directive (not a string/comment).
function is_include_stmt(sequence trimmed)
	if length(trimmed) < 9 then
		return 0
	end if
	if not equal(trimmed[1 .. 8], "include ") and not equal(trimmed[1 .. 8], "include\t") then
		return 0
	end if
	return 1
end function

-- Hoist top-level `include ...` statements from `<% ... %>` body code so `.eup`
-- pages can directly include stdlib or ecosystem libraries (e.g. `ext/sqlite/sqlite.e`).
-- Preserves line numbers in the body by replacing hoisted lines with a comment.
-- Returns `{hoisted_includes_list, rewritten_body}`.
function hoist_top_includes(sequence body_code)
	sequence hoisted = {}
	sequence out = ""
	integer n = length(body_code)
	integer i = 1
	integer in_code_block = 0

	while i <= n do
		integer nl = find('\n', body_code, i)
		sequence line_text = ""
		integer has_nl = 0
		if nl > 0 then
			line_text = body_code[i .. nl - 1]
			has_nl = 1
			i = nl + 1
		else
			line_text = body_code[i .. $]
			i = n + 1
		end if

		sequence stripped = line_text
		if length(stripped) > 0 and stripped[$] = '\r' then
			stripped = stripped[1 .. $ - 1]
		end if
		sequence trimmed = text:trim(stripped)

		if match("res_write(", trimmed) = 1 or match("res_write_escaped(", trimmed) = 1 then
			in_code_block = 0
			out &= line_text
		elsif match("-- @eup:", trimmed) = 1 then
			in_code_block = 1
			out &= line_text
		elsif in_code_block and is_include_stmt(trimmed) then
			if not equal(trimmed, "include std/map.e") and
			   not equal(trimmed, "include std/error.e") and
			   not equal(trimmed, "include ext/web/http.e") then
				hoisted = add_unique(hoisted, trimmed)
			end if
			out &= "-- hoisted: " & trimmed
		else
			out &= line_text
		end if

		if has_nl then
			out = append(out, '\n')
		end if
	end while

	return {hoisted, out}
end function

--**
-- Transpile a single `.eup` file into a standalone `.e` module at `out_e_path`.
-- Wraps the generated code in a `public procedure web_page_<slug>()` function
-- (or uses `proc_name` if specified). Returns `1` on success, `0` on failure.
public function web_transpile_file(sequence eup_path, sequence out_e_path, sequence proc_name = "")
	g_last_error = ""
	sequence res = transpile_recursive(eup_path, {}, {})
	if res[1] = 0 then
		g_last_error = res[2]
		return 0
	end if

	sequence routine_name = proc_name
	if length(routine_name) = 0 then
		routine_name = "web_page_" & make_slug(filesys:filename(eup_path))
	end if

	sequence parent = to_native_path(filesys:dirname(out_e_path))
	if length(parent) > 0 and not filesys:file_exists(parent) then
		filesys:create_directory(parent, 448, 1)
	end if

	sequence hoisted_res = hoist_top_includes(res[2])
	sequence extra_includes = hoisted_res[1]
	sequence body_code = hoisted_res[2]

	sequence code = "-- Generated by web/compiler.e from " & norm_slashes(eup_path) & "\n"
	code &= "include std/map.e\n"
	code &= "include std/error.e\n"
	code &= "include ext/web/http.e\n"
	for i = 1 to length(extra_includes) do
		code &= extra_includes[i] & "\n"
	end for
	code &= "\n"
	code &= "public procedure " & routine_name & "()\n"
	code &= body_code
	code &= "end procedure\n"

	integer ok = io:write_file(out_e_path, code, io:BINARY_MODE)
	if ok = -1 then
		g_last_error = "failed to write output file: " & norm_slashes(out_e_path)
		return 0
	end if
	return 1
end function

--**
-- Return the list of transitive `<%@ include %>` file paths referenced by `eup_path`.
-- Returns `{}` if there are no includes or if parsing fails (check `web_compiler_last_error()`).
public function web_get_includes(sequence eup_path)
	sequence res = web_transpile_source(eup_path)
	return res[3]
end function

--**
-- Transpile all non-partial `.eup` pages under `pages_dir` into `out_dir` and
-- generate `out_dir/routes_gen.e` exporting `web_get_embedded_routes()`
-- (automatically loaded and registered by `web_create()` under `-D WEB_PROD_BUNDLE`).
-- Returns `1` on success, `0` on failure.
public function web_build_project(sequence pages_dir, sequence out_dir)
	g_last_error = ""
	if not filesys:file_exists(pages_dir) then
		g_last_error = "pages_dir not found: " & norm_slashes(pages_dir)
		return 0
	end if
	sequence native_out_dir = to_native_path(out_dir)
	if not filesys:file_exists(native_out_dir) then
		filesys:create_directory(native_out_dir, 448, 1)
	end if

	sequence all_files = sort_entries(collect_eup_files(pages_dir, ""))
	sequence includes_section = ""
	sequence register_section = ""
	integer page_count = 0

	for i = 1 to length(all_files) do
		sequence rel = all_files[i][1]
		sequence full = all_files[i][2]
		if is_partial_rel(rel) then
			continue
		end if

		sequence slug = make_slug(rel)
		sequence proc_name = "web_page_" & slug
		sequence e_name = "page_" & slug & ".e"
		sequence out_e = norm_slashes(out_dir) & "/" & e_name
		sequence route_path = rel_to_route_path(rel)

		if not web_transpile_file(full, out_e, proc_name) then
			return 0
		end if

		includes_section &= "public include " & e_name & "\n"
		register_section &= sprintf("\t\t{\"*\", \"%s\", routine_id(\"%s\")}", {
			route_path, proc_name
		})
		page_count += 1
		if i < length(all_files) then
			register_section &= ","
		end if
		register_section &= "\n"
	end for

	-- Strip any trailing comma before closing brace (if last file was a partial)
	while length(register_section) > 0 and (register_section[$] = '\n' or register_section[$] = ',') do
		register_section = register_section[1 .. $ - 1]
	end while
	if length(register_section) > 0 then
		register_section &= "\n"
	end if

	sequence routes_code = "-- Auto-generated by ext/web/compiler.e (web_build_project)\n"
	routes_code &= sprintf("-- Pages compiled: %d\n", page_count)
	routes_code &= "include ext/web/http.e\n"
	routes_code &= includes_section & "\n"
	routes_code &= "public function web_get_embedded_routes()\n"
	routes_code &= "\treturn {\n"
	routes_code &= register_section
	routes_code &= "\t}\n"
	routes_code &= "end function\n"

	sequence routes_path = norm_slashes(out_dir) & "/routes_gen.e"
	integer ok = io:write_file(routes_path, routes_code, io:BINARY_MODE)
	if ok = -1 then
		g_last_error = "failed to write routes_gen.e: " & routes_path
		return 0
	end if
	return 1
end function
