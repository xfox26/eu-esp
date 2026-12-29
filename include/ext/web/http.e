--**
-- Per-request/thread HTTP context API (`req_*`, `res_*`, `session_*`, `app_*`,
-- uploads, and `html_escape` / `url_encode` / `url_decode` / `web_safe_filename`).
--
-- In `WEB_PROD`, each worker thread inherits its own isolated snapshot of all
-- module-level request/response variables when spawned by `thread_create()`,
-- so per-request context requires zero locking. Application and session
-- stores use shared handles (`syncmap:new`, `shared_create`, `mutex_create`)
-- initialized on the main thread before workers start.

namespace web_http

include std/map.e
include std/text.e
include std/convert.e
include std/filesys.e
include std/io.e
include std/hash.e
include std/types.e
include std/thread.e
include std/syncmap.e

constant HEX_DIGITS = "0123456789ABCDEF"
constant SAFE_FILENAME_MAX = 200
constant WIN_RESERVED_NAMES = {
	"CON", "PRN", "AUX", "NUL",
	"COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
	"LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"
}

-- ============================================================================
-- Shared cross-thread state (handles created on main thread before workers)
-- ============================================================================

sequence g_app_store = syncmap:new()
sequence g_app_counters = syncmap:new()
atom g_app_init_mtx = mutex_create()
sequence g_sessions = syncmap:new()
atom g_session_mtx = mutex_create()
atom g_sid_counter = shared_create(0)

-- ============================================================================
-- Per-thread / per-request isolated context
-- ============================================================================

sequence ctx_method = "GET"
sequence ctx_path = "/"
sequence ctx_body = ""
sequence ctx_ip = "127.0.0.1"
map:map ctx_query = map:new()
map:map ctx_form = map:new()
map:map ctx_params = map:new()
map:map ctx_headers = map:new()
map:map ctx_cookies = map:new()
map:map ctx_uploads = map:new()        -- field -> sequence of file_info maps
sequence ctx_saved_uploads = {}        -- tmp_path strings already moved/saved

integer ctx_res_status = 200
map:map ctx_res_headers = map:new()    -- lowercase key -> {orig_name, value}
-- Track highest map handle allocated internally (including std/map.e internal tables)
-- so res_json(small_int) never dumps internal lookup maps or ctx_* maps.
integer g_last_internal_map = ctx_res_headers
sequence ctx_res_cookies = {}          -- sequence of Set-Cookie header values
sequence ctx_res_body = ""
integer ctx_res_ended = 0

sequence ctx_session_id = ""
integer ctx_session_dirty = 0          -- 1 if a new session cookie must be emitted
integer ctx_session_destroyed = 0

-- ============================================================================
-- Internal helpers
-- ============================================================================

function is_unreserved_url_byte(integer c)
	if (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') then
		return 1
	end if
	return c = '-' or c = '_' or c = '.' or c = '~'
end function

function hex_val(integer c)
	if c >= '0' and c <= '9' then
		return c - '0'
	elsif c >= 'A' and c <= 'F' then
		return c - 'A' + 10
	elsif c >= 'a' and c <= 'f' then
		return c - 'a' + 10
	end if
	return -1
end function

function kv_find(sequence pairs, object key)
	for i = 1 to length(pairs) do
		if equal(pairs[i][1], key) then
			return i
		end if
	end for
	return 0
end function

function value_to_text(object data)
	if types:string(data) then
		return data
	end if
	return convert:to_string(data)
end function

function json_escape_string(sequence s)
	sequence out = "\""
	for i = 1 to length(s) do
		integer c = s[i]
		switch c do
			case '"' then
				out &= "\\\""
			case '\\' then
				out &= "\\\\"
			case 8 then
				out &= "\\b"
			case 12 then
				out &= "\\f"
			case '\n' then
				out &= "\\n"
			case '\r' then
				out &= "\\r"
			case '\t' then
				out &= "\\t"
			case else
				if c >= 0 and c < 32 then
					out &= sprintf("\\u%04x", c)
				else
					out = append(out, c)
				end if
		end switch
	end for
	out = append(out, '"')
	return out
end function

function json_encode_value(object val)
	if types:string(val) then
		return json_escape_string(val)
	elsif atom(val) then
		return convert:to_string(val)
	else
		sequence out = "["
		for i = 1 to length(val) do
			if i > 1 then
				out = append(out, ',')
			end if
			out &= json_encode_value(val[i])
		end for
		out = append(out, ']')
		return out
	end if
end function

function json_encode_map(map:map m)
	sequence pairs = map:pairs(m)
	sequence out = "{"
	for i = 1 to length(pairs) do
		if i > 1 then
			out = append(out, ',')
		end if
		out &= json_escape_string(value_to_text(pairs[i][1]))
		out = append(out, ':')
		out &= json_encode_value(pairs[i][2])
	end for
	out = append(out, '}')
	return out
end function

function looks_like_raw_json(sequence s)
	sequence t = text:trim(s)
	if length(t) = 0 then
		return 0
	end if
	integer first = t[1]
	integer last = t[$]
	if (first = '{' and last = '}') or (first = '[' and last = ']') then
		return 1
	end if
	if equal(t, "true") or equal(t, "false") or equal(t, "null") then
		return 1
	end if
	return 0
end function

function path_is_saved(sequence tmp_path)
	for i = 1 to length(ctx_saved_uploads) do
		if equal(ctx_saved_uploads[i], tmp_path) then
			return 1
		end if
	end for
	return 0
end function

function generate_session_id()
	atom seq_num = shared_add(g_sid_counter, 1)
	atom now_us = floor(time() * 1000000)
	atom tid = thread_self()
	sequence seed1 = sprintf("web-sid:%d:%.0f:%d", {tid, now_us, seq_num})
	sequence seed2 = sprintf("web-mix:%d:%.0f:%d", {seq_num, now_us + 7919, tid + 131})
	atom h1 = hash(seed1, stdhash:HSIEH30)
	atom h2 = hash(seed2, stdhash:HSIEH30)
	atom h3 = hash(seed1 & seed2, stdhash:ADLER32)
	return sprintf("%08x%08x%08x%08x", {
		and_bits(h1, #FFFFFFFF),
		and_bits(h2, #FFFFFFFF),
		and_bits(h3, #FFFFFFFF),
		and_bits(seq_num, #FFFFFFFF)
	})
end function

function is_win_reserved_name(sequence name)
	sequence base = name
	integer dot = find('.', base)
	if dot > 0 then
		base = base[1 .. dot - 1]
	end if
	base = text:upper(base)
	for i = 1 to length(WIN_RESERVED_NAMES) do
		if equal(base, WIN_RESERVED_NAMES[i]) then
			return 1
		end if
	end for
	return 0
end function

function is_invalid_filename_char(integer c)
	if c < 32 or c = 127 then
		return 1
	end if
	return find(c, "<>:\"/\\|?*") > 0
end function

-- ============================================================================
-- Utilities
-- ============================================================================

--**
-- Escape HTML special characters (`&`, `<`, `>`, `"`, `'`) to prevent XSS.
public function html_escape(object s)
	sequence src = value_to_text(s)
	integer needs_escape = 0
	for i = 1 to length(src) do
		integer c = src[i]
		if c = '&' or c = '<' or c = '>' or c = '"' or c = '\'' then
			needs_escape = 1
			exit
		end if
	end for
	if not needs_escape then
		return src
	end if

	sequence out = ""
	integer seg_start = 1
	for i = 1 to length(src) do
		integer c = src[i]
		sequence repl = ""
		switch c do
			case '&' then repl = "&amp;"
			case '<' then repl = "&lt;"
			case '>' then repl = "&gt;"
			case '"' then repl = "&quot;"
			case '\'' then repl = "&#39;"
		end switch
		if length(repl) > 0 then
			if i > seg_start then
				out &= src[seg_start .. i - 1]
			end if
			out &= repl
			seg_start = i + 1
		end if
	end for
	if seg_start <= length(src) then
		out &= src[seg_start .. $]
	end if
	return out
end function

--**
-- Percent-encode a string according to RFC 3986.
public function url_encode(sequence s)
	sequence out = ""
	for i = 1 to length(s) do
		integer c = s[i]
		if c < 0 then
			c = and_bits(c, #FF)
		elsif c > 255 then
			c = and_bits(c, #FF)
		end if
		if is_unreserved_url_byte(c) then
			out = append(out, c)
		else
			out = append(out, '%')
			out = append(out, HEX_DIGITS[floor(c / 16) + 1])
			out = append(out, HEX_DIGITS[remainder(c, 16) + 1])
		end if
	end for
	return out
end function

--**
-- Decode a percent-encoded URL string (`+` becomes space, `%XX` becomes byte).
-- Invalid `%` sequences are preserved literally.
public function url_decode(sequence s)
	sequence out = ""
	integer n = length(s)
	integer i = 1
	while i <= n do
		integer c = s[i]
		if c = '+' then
			out = append(out, ' ')
			i += 1
		elsif c = '%' and i + 2 <= n then
			integer hi = hex_val(s[i + 1])
			integer lo = hex_val(s[i + 2])
			if hi >= 0 and lo >= 0 then
				out = append(out, hi * 16 + lo)
				i += 3
			else
				out = append(out, c)
				i += 1
			end if
		else
			out = append(out, c)
			i += 1
		end if
	end while
	return out
end function

--**
-- Sanitize an uploaded filename, stripping path traversal (`../`), directory
-- separators (`/` and `\`), control/forbidden characters, and Windows reserved names.
-- Returns `""` if no safe filename remains.
public function web_safe_filename(sequence raw_name)
	if length(raw_name) = 0 then
		return ""
	end if

	-- Normalize backslashes to forward slashes and drop any directory prefix
	sequence s = raw_name
	integer last_sep = 0
	for i = 1 to length(s) do
		if s[i] = '\\' then
			s[i] = '/'
		end if
		if s[i] = '/' then
			last_sep = i
		end if
	end for
	if last_sep > 0 then
		if last_sep >= length(s) then
			return ""
		end if
		s = s[last_sep + 1 .. $]
	end if

	-- Replace invalid/control characters with '_'
	for i = 1 to length(s) do
		if is_invalid_filename_char(s[i]) then
			s[i] = '_'
		end if
	end for

	-- Trim surrounding spaces and leading/trailing dots
	s = text:trim(s)
	while length(s) > 0 and (s[1] = '.' or s[1] = ' ') do
		s = s[2 .. $]
	end while
	while length(s) > 0 and (s[$] = '.' or s[$] = ' ') do
		s = s[1 .. $ - 1]
	end while

	if length(s) = 0 or equal(s, ".") or equal(s, "..") then
		return ""
	end if

	-- Reject any surviving ".." sequence inside the basename
	while match("..", s) > 0 do
		integer pos = match("..", s)
		s = s[1 .. pos - 1] & "_" & s[pos + 2 .. $]
	end while

	if is_win_reserved_name(s) then
		s = "_" & s
	end if

	-- Enforce maximum length while preserving extension when practical
	if length(s) > SAFE_FILENAME_MAX then
		sequence ext = ""
		integer dot = 0
		for i = length(s) to 1 by -1 do
			if s[i] = '.' then
				dot = i
				exit
			end if
		end for
		if dot > 1 and (length(s) - dot) <= 16 then
			ext = s[dot .. $]
			s = s[1 .. SAFE_FILENAME_MAX - length(ext)] & ext
		else
			s = s[1 .. SAFE_FILENAME_MAX]
		end if
	end if

	return s
end function

-- ============================================================================
-- Context management (used by web/server.e, WEB_DEV runner, and tests)
-- ============================================================================

--**
-- Ensure a fresh, empty request/response context for the current thread.
public procedure web_ctx_reset()
	ctx_method = "GET"
	ctx_path = "/"
	ctx_body = ""
	ctx_ip = "127.0.0.1"
	map:clear(ctx_query)
	map:clear(ctx_form)
	map:clear(ctx_params)
	map:clear(ctx_headers)
	map:clear(ctx_cookies)
	map:clear(ctx_uploads)
	ctx_saved_uploads = {}

	ctx_res_status = 200
	map:clear(ctx_res_headers)
	ctx_res_cookies = {}
	ctx_res_body = ""
	ctx_res_ended = 0

	ctx_session_id = ""
	ctx_session_dirty = 0
	ctx_session_destroyed = 0
end procedure

--**
-- Populate the active request context from a map.
-- Recognized keys: `"method"`, `"path"`, `"query"`, `"form"`, `"params"`,
-- `"headers"`, `"cookies"`, `"body"`, `"ip"`, `"uploads"`.
public procedure web_ctx_set_request(map:map req)
	web_ctx_reset()

	if map:has(req, "method") then
		ctx_method = text:upper(map:get(req, "method", "GET"))
	end if
	if map:has(req, "path") then
		ctx_path = map:get(req, "path", "/")
	end if
	if map:has(req, "body") then
		ctx_body = map:get(req, "body", "")
	end if
	if map:has(req, "ip") then
		ctx_ip = map:get(req, "ip", "127.0.0.1")
	end if

	if map:has(req, "query") then
		object q = map:get(req, "query", 0)
		if not equal(q, 0) and map:map(q) then
			map:copy(q, ctx_query)
		end if
	end if
	if map:has(req, "form") then
		object f = map:get(req, "form", 0)
		if not equal(f, 0) and map:map(f) then
			map:copy(f, ctx_form)
		end if
	end if
	if map:has(req, "params") then
		object p = map:get(req, "params", 0)
		if not equal(p, 0) and map:map(p) then
			map:copy(p, ctx_params)
		end if
	end if
	if map:has(req, "headers") then
		object h = map:get(req, "headers", 0)
		if not equal(h, 0) and map:map(h) then
			sequence pairs = map:pairs(h)
			for i = 1 to length(pairs) do
				map:put(ctx_headers, text:lower(value_to_text(pairs[i][1])), pairs[i][2])
			end for
		end if
	end if
	if map:has(req, "cookies") then
		object ck = map:get(req, "cookies", 0)
		if not equal(ck, 0) and map:map(ck) then
			map:copy(ck, ctx_cookies)
		end if
	end if
	if map:has(req, "uploads") then
		object u = map:get(req, "uploads", 0)
		if not equal(u, 0) and map:map(u) then
			map:copy(u, ctx_uploads)
		end if
	end if

	if map:has(ctx_cookies, "WEB_SID") then
		object sid = map:get(ctx_cookies, "WEB_SID", "")
		if types:string(sid) then
			ctx_session_id = sid
		end if
	end if
end procedure

--**
-- Set route parameters extracted by the router.
public procedure web_ctx_set_route_params(map:map params)
	map:clear(ctx_params)
	map:copy(params, ctx_params)
end procedure

--**
-- Set parsed uploaded files map (`field -> sequence of file_info maps`).
public procedure web_ctx_set_uploads(map:map files_map)
	map:clear(ctx_uploads)
	map:copy(files_map, ctx_uploads)
end procedure

--**
-- Explicitly set the active session ID (used by `WEB_DEV` runner or tests).
public procedure web_ctx_set_session_id(sequence sid)
	ctx_session_id = sid
	ctx_session_dirty = 0
	ctx_session_destroyed = 0
end procedure

--**
-- Return the current session ID (`""` if no session has been started yet).
public function web_ctx_get_session_id()
	return ctx_session_id
end function

--**
-- Return `1` if `res_end()` has been called for the active request.
public function web_ctx_is_ended()
	return ctx_res_ended
end function

--**
-- Return the list of temporary upload paths already saved via `req_file_save()`.
public function web_ctx_get_saved_uploads()
	return ctx_saved_uploads
end function

--**
-- Return all temporary upload paths that have not been moved via `req_file_save()`.
public function web_ctx_get_uploads_to_cleanup()
	sequence paths = {}
	sequence pairs = map:pairs(ctx_uploads)
	for i = 1 to length(pairs) do
		sequence file_list = pairs[i][2]
		for j = 1 to length(file_list) do
			object info = file_list[j]
			if not equal(info, 0) and map:map(info) and map:has(info, "tmp_path") then
				sequence tp = map:get(info, "tmp_path", "")
				if length(tp) > 0 and not path_is_saved(tp) then
					paths = append(paths, tp)
				end if
			end if
		end for
	end for
	return paths
end function

--**
-- Delete all temporary uploaded files that were not saved with `req_file_save()`.
public procedure web_ctx_cleanup_uploads()
	sequence paths = web_ctx_get_uploads_to_cleanup()
	for i = 1 to length(paths) do
		if filesys:file_exists(paths[i]) then
			filesys:delete_file(paths[i])
		end if
	end for
end procedure

--**
-- Snapshot the current response state as a map containing:
-- `"status"`, `"headers"` (list of `{name, value}`), `"cookies"` (list of strings),
-- `"body"`, `"ended"`, and `"session_id"`.
public function web_ctx_get_response()
	map:map res = map:new()
	map:put(res, "status", ctx_res_status)

	sequence hdr_list = {}
	sequence pairs = map:pairs(ctx_res_headers)
	for i = 1 to length(pairs) do
		hdr_list = append(hdr_list, pairs[i][2])
	end for
	map:put(res, "headers", hdr_list)

	sequence cookies = ctx_res_cookies
	if ctx_session_destroyed and length(ctx_session_id) > 0 then
		cookies = append(cookies, "WEB_SID=; Path=/; Max-Age=0; HttpOnly")
	elsif ctx_session_dirty and length(ctx_session_id) > 0 then
		cookies = append(cookies, "WEB_SID=" & ctx_session_id & "; Path=/; HttpOnly; SameSite=Lax")
	end if
	map:put(res, "cookies", cookies)
	map:put(res, "body", ctx_res_body)
	map:put(res, "ended", ctx_res_ended)
	map:put(res, "session_id", ctx_session_id)
	return res
end function

-- ============================================================================
-- Request API
-- ============================================================================

--**
-- Return the HTTP method of the current request (e.g. `"GET"`, `"POST"`).
public function req_method()
	return ctx_method
end function

--**
-- Return the decoded path of the current request (without query string).
public function req_path()
	return ctx_path
end function

--**
-- Return a query string parameter by name, or `def` if missing.
public function req_query(sequence name, object def = "")
	return map:get(ctx_query, name, def)
end function

--**
-- Return a POST form field by name, or `def` if missing.
public function req_form(sequence name, object def = "")
	return map:get(ctx_form, name, def)
end function

--**
-- Return a parameter checking route params first, then query string, then form body.
public function req_param(sequence name, object def = "")
	if map:has(ctx_params, name) then
		return map:get(ctx_params, name, def)
	end if
	if map:has(ctx_query, name) then
		return map:get(ctx_query, name, def)
	end if
	if map:has(ctx_form, name) then
		return map:get(ctx_form, name, def)
	end if
	return def
end function

--**
-- Return a request header value (case-insensitive), or `def` if missing.
public function req_header(sequence name, object def = "")
	return map:get(ctx_headers, text:lower(name), def)
end function

--**
-- Return a request cookie value by name, or `def` if missing.
public function req_cookie(sequence name, object def = "")
	return map:get(ctx_cookies, name, def)
end function

--**
-- Return the raw request body bytes/string.
public function req_body()
	return ctx_body
end function

--**
-- Return the remote client IP address.
public function req_ip()
	return ctx_ip
end function

-- ============================================================================
-- Upload API
-- ============================================================================

--**
-- Return `1` if at least one file was uploaded under `field`, else `0`.
public function req_has_file(sequence field)
	if not map:has(ctx_uploads, field) then
		return 0
	end if
	sequence list = map:get(ctx_uploads, field, {})
	return length(list) > 0
end function

--**
-- Return all uploaded file info maps for `field` (or `{}` if none).
public function req_files(sequence field)
	return map:get(ctx_uploads, field, {})
end function

--**
-- Return the first uploaded file info map for `field` containing
-- `"filename"`, `"content_type"`, `"size"`, and `"tmp_path"`, or `0` if absent.
public function req_file(sequence field)
	sequence list = req_files(field)
	if length(list) = 0 then
		return 0
	end if
	return list[1]
end function

--**
-- Read the raw binary bytes of an uploaded file from its `"tmp_path"`.
public function req_file_bytes(object file_info)
	if equal(file_info, 0) or not map:map(file_info) or not map:has(file_info, "tmp_path") then
		return ""
	end if
	sequence tp = map:get(file_info, "tmp_path", "")
	if length(tp) = 0 or not filesys:file_exists(tp) then
		return ""
	end if
	object data = io:read_file(tp, io:BINARY_MODE)
	if atom(data) then
		return ""
	end if
	return data
end function

--**
-- Move an uploaded temporary file to `dest_path`, creating parent directories
-- if needed, and mark it saved so automatic cleanup will not remove it.
-- Returns `1` on success, `0` on failure.
public function req_file_save(object file_info, sequence dest_path)
	if equal(file_info, 0) or not map:map(file_info) or not map:has(file_info, "tmp_path") then
		return 0
	end if
	if length(dest_path) = 0 then
		return 0
	end if
	sequence tp = map:get(file_info, "tmp_path", "")
	if length(tp) = 0 or path_is_saved(tp) or not filesys:file_exists(tp) then
		return 0
	end if

	sequence parent = filesys:pathname(dest_path)
	if length(parent) > 0 then
		ifdef WINDOWS then
			for i = 1 to length(parent) do
				if parent[i] = '/' then
					parent[i] = '\\'
				end if
			end for
		end ifdef
		if not filesys:file_exists(parent) then
			filesys:create_directory(parent, 448, 1)
		end if
	end if

	integer ok = filesys:move_file(tp, dest_path, 1)
	if not ok then
		-- Cross-device fallback (e.g. /tmp -> workspace filesystem)
		if filesys:copy_file(tp, dest_path, 1) then
			filesys:delete_file(tp)
			ok = 1
		end if
	end if

	if ok then
		ctx_saved_uploads = append(ctx_saved_uploads, tp)
		return 1
	end if
	return 0
end function

-- ============================================================================
-- Response API
-- ============================================================================

--**
-- Append raw data (text, bytes, or converted value) to the response body.
public procedure res_write(object data)
	if ctx_res_ended then
		return
	end if
	if types:string(data) then
		ctx_res_body &= data
	else
		ctx_res_body &= convert:to_string(data)
	end if
end procedure

--**
-- Convert `data` to string, HTML-escape it, and append to the response body.
public procedure res_write_escaped(object data)
	if ctx_res_ended then
		return
	end if
	ctx_res_body &= html_escape(data)
end procedure

--**
-- Append data followed by `\n` to the response body.
public procedure res_writeln(object data)
	if ctx_res_ended then
		return
	end if
	res_write(data)
	ctx_res_body = append(ctx_res_body, '\n')
end procedure

--**
-- Set the HTTP response status code (e.g. `200`, `404`, `500`).
public procedure res_status(integer code)
	if ctx_res_ended then
		return
	end if
	ctx_res_status = code
end procedure

--**
-- Set a response header (replaces any previous header with the same name, case-insensitive).
public procedure res_header(sequence name, sequence value)
	if ctx_res_ended then
		return
	end if
	sequence key = text:lower(name)
	if equal(key, "set-cookie") then
		ctx_res_cookies = append(ctx_res_cookies, value)
	else
		map:put(ctx_res_headers, key, {name, value})
	end if
end procedure

--**
-- Append a `Set-Cookie` header.
-- Optional `opts` map keys: `"path"`, `"domain"`, `"max_age"`, `"expires"`,
-- `"http_only"`, `"secure"`, `"same_site"`.
public procedure res_cookie(sequence name, sequence val, object opts = 0)
	if ctx_res_ended then
		return
	end if
	sequence header_val = name & "=" & url_encode(val)
	integer has_path = 0

	if not equal(opts, 0) and map:map(opts) then
		if map:has(opts, "path") then
			header_val &= "; Path=" & value_to_text(map:get(opts, "path", "/"))
			has_path = 1
		end if
		if map:has(opts, "domain") then
			header_val &= "; Domain=" & value_to_text(map:get(opts, "domain", ""))
		end if
		if map:has(opts, "max_age") then
			header_val &= sprintf("; Max-Age=%d", map:get(opts, "max_age", 0))
		end if
		if map:has(opts, "expires") then
			header_val &= "; Expires=" & value_to_text(map:get(opts, "expires", ""))
		end if
		if map:has(opts, "same_site") then
			header_val &= "; SameSite=" & value_to_text(map:get(opts, "same_site", "Lax"))
		end if
		if map:get(opts, "secure", 0) then
			header_val &= "; Secure"
		end if
		if map:get(opts, "http_only", 0) then
			header_val &= "; HttpOnly"
		end if
	end if

	if not has_path then
		header_val &= "; Path=/"
	end if
	ctx_res_cookies = append(ctx_res_cookies, header_val)
end procedure

--**
-- Respond with an HTTP redirect to `url` (default `302`) and end the response.
public procedure res_redirect(sequence url, integer code = 302)
	if ctx_res_ended then
		return
	end if
	ctx_res_status = code
	map:put(ctx_res_headers, "location", {"Location", url})
	ctx_res_body = ""
	ctx_res_ended = 1
end procedure

--**
-- Respond with JSON content and HTTP status `code` (default `200`).
-- Accepts a raw JSON string (`{...}`, `[...]`, `true`, `false`, `null`),
-- a plain string (JSON-quoted), a sequence (JSON array), or a `std/map` (JSON object).
public procedure res_json(object data, integer code = 200)
	if ctx_res_ended then
		return
	end if
	ctx_res_status = code
	map:put(ctx_res_headers, "content-type", {"Content-Type", "application/json; charset=utf-8"})
	ctx_res_body = ""

	if types:string(data) then
		if looks_like_raw_json(data) then
			ctx_res_body = data
		else
			ctx_res_body = json_escape_string(data)
		end if
	elsif sequence(data) then
		ctx_res_body = json_encode_value(data)
	elsif map:map(data) and data > g_last_internal_map then
		ctx_res_body = json_encode_map(data)
	else
		ctx_res_body = convert:to_string(data)
	end if
end procedure

--**
-- Clear the buffered response body.
public procedure res_clear()
	if ctx_res_ended then
		return
	end if
	ctx_res_body = ""
end procedure

--**
-- Mark the response as finished so subsequent writes are ignored.
public procedure res_end()
	ctx_res_ended = 1
end procedure

-- ============================================================================
-- Session & Application Shared State API
-- ============================================================================

--**
-- Retrieve a value from the current client session, or `def` if missing.
public function session_get(object key, object def = 0)
	if length(ctx_session_id) = 0 then
		return def
	end if
	object pairs = syncmap:get(g_sessions, ctx_session_id, 0)
	if atom(pairs) then
		return def
	end if
	integer idx = kv_find(pairs, key)
	if idx > 0 then
		return pairs[idx][2]
	end if
	return def
end function

--**
-- Store a value in the current client session, creating a session ID cookie if needed.
public procedure session_set(object key, object val)
	if length(ctx_session_id) = 0 then
		ctx_session_id = generate_session_id()
		ctx_session_dirty = 1
		ctx_session_destroyed = 0
	end if
	mutex_lock(g_session_mtx)
	object pairs = syncmap:get(g_sessions, ctx_session_id, {})
	if atom(pairs) then
		pairs = {}
	end if
	integer idx = kv_find(pairs, key)
	if idx > 0 then
		pairs[idx][2] = val
	else
		pairs = append(pairs, {key, val})
	end if
	syncmap:put(g_sessions, ctx_session_id, pairs)
	mutex_unlock(g_session_mtx)
end procedure

--**
-- Destroy the current client session and expire its `WEB_SID` cookie.
public procedure session_destroy()
	if length(ctx_session_id) > 0 then
		syncmap:remove(g_sessions, ctx_session_id)
		ctx_session_destroyed = 1
		ctx_session_dirty = 0
	end if
end procedure

--**
-- Retrieve an application-wide shared value, or `def` if missing.
public function app_get(object key, object def = 0)
	object sv = syncmap:get(g_app_counters, key, 0)
	if not equal(sv, 0) then
		return shared_get(sv)
	end if
	return syncmap:get(g_app_store, key, def)
end function

--**
-- Store an application-wide shared value visible to all worker threads.
public procedure app_set(object key, object val)
	object sv = syncmap:get(g_app_counters, key, 0)
	if not equal(sv, 0) then
		if atom(val) then
			shared_set(sv, val)
			return
		end if
		mutex_lock(g_app_init_mtx)
		syncmap:put(g_app_store, key, val)
		syncmap:remove(g_app_counters, key)
		mutex_unlock(g_app_init_mtx)
		return
	end if
	syncmap:put(g_app_store, key, val)
end procedure

--**
-- Atomically increment an application-wide numeric counter by `delta` (default `1`)
-- using `std/thread.e:shared_add()` and return the updated value.
public function app_inc(object key, atom delta = 1)
	object sv = syncmap:get(g_app_counters, key, 0)
	if not equal(sv, 0) then
		return shared_add(sv, delta)
	end if

	mutex_lock(g_app_init_mtx)
	sv = syncmap:get(g_app_counters, key, 0)
	if equal(sv, 0) then
		object cur = syncmap:get(g_app_store, key, 0)
		atom start_val = 0
		if atom(cur) then
			start_val = cur
		end if
		sv = shared_create(start_val)
		syncmap:put(g_app_counters, key, sv)
		syncmap:remove(g_app_store, key)
	end if
	mutex_unlock(g_app_init_mtx)
	return shared_add(sv, delta)
end function

-- ============================================================================
-- Dev-subprocess state synchronization helpers
-- ============================================================================

--**
-- Export the active session snapshot (`{sid, dirty, destroyed, pairs}`).
public function web_session_export_current()
	object pairs = {}
	if length(ctx_session_id) > 0 and not ctx_session_destroyed then
		object cur = syncmap:get(g_sessions, ctx_session_id, {})
		if sequence(cur) then
			pairs = cur
		end if
	end if
	return {ctx_session_id, ctx_session_dirty, ctx_session_destroyed, pairs}
end function

--**
-- Apply a session snapshot returned by an `WEB_DEV` subprocess.
public procedure web_session_apply(sequence sid, integer destroyed, sequence pairs)
	if length(sid) = 0 then
		return
	end if
	if destroyed then
		syncmap:remove(g_sessions, sid)
	else
		syncmap:put(g_sessions, sid, pairs)
	end if
end procedure

--**
-- Export all application-wide keys and values as `{ {key, val}, ... }`.
public function web_app_export_all()
	sequence out = {}
	sequence ckeys = syncmap:keys(g_app_counters)
	for i = 1 to length(ckeys) do
		object sv = syncmap:get(g_app_counters, ckeys[i], 0)
		if not equal(sv, 0) then
			out = append(out, {ckeys[i], shared_get(sv)})
		end if
	end for
	sequence skeys = syncmap:keys(g_app_store)
	for i = 1 to length(skeys) do
		out = append(out, {skeys[i], syncmap:get(g_app_store, skeys[i], 0)})
	end for
	return out
end function

--**
-- Merge `{ {key, val}, ... }` into the application store (used by `WEB_DEV`).
public procedure web_app_apply_all(sequence pairs)
	for i = 1 to length(pairs) do
		app_set(pairs[i][1], pairs[i][2])
	end for
end procedure
