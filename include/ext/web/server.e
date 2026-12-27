--**
-- Multi-thread HTTP/1.1 server with routing, middleware, static `ETag`/`304`,
-- `"WEB1"` overlay loading, graceful shutdown, `WEB_DEV` hot-reload, and
-- `WEB_PROD` native OS worker pool with `try_call()` crash isolation.

namespace web_server

include std/net/socket.e
include std/thread.e
include std/try.e
include std/error.e
include std/map.e
include std/text.e
include std/convert.e
include std/io.e
include std/filesys.e
include std/serialize.e
include std/hash.e
include std/process.e

public include ext/web/http.e
public include ext/web/compiler.e
public include ext/web/overlay.e
public include ext/web/multipart.e

--** Development mode: hot-reload `.eup` pages via isolated `eui` subprocess.
public constant WEB_DEV  = 1
--** Production mode: in-process native OS worker pool with `try_call()` crash isolation.
public constant WEB_PROD = 2

constant DEFAULT_PORT             = 8080
constant DEFAULT_HOST             = "127.0.0.1"
constant DEFAULT_MAX_BODY_BYTES   = 16777216   -- 16 MiB
constant DEFAULT_MAX_UPLOAD_BYTES = 10485760   -- 10 MiB
constant DEFAULT_UPLOAD_TMP_DIR   = "./tmp/uploads"
constant DEFAULT_CACHE_DIR        = ".eup_cache"
constant MAX_HEADER_BYTES         = 65536      -- 64 KiB
constant DEV_RESULT_MARKER        = "__WEB_DEV_RES__:"

-- Server record indices
constant S_HOST             = 1
constant S_PORT             = 2
constant S_WORKERS          = 3
constant S_MODE             = 4
constant S_PAGES_DIR        = 5
constant S_STATIC_DIR       = 6
constant S_MAX_BODY_BYTES   = 7
constant S_MAX_UPLOAD_BYTES = 8
constant S_UPLOAD_TMP_DIR   = 9
constant S_CACHE_DIR        = 10
constant S_EUI_PATH         = 11
constant S_ROUTES           = 12   -- {method, pattern, segments, is_param, handler_rid}
constant S_STATIC_MOUNTS    = 13   -- {url_prefix, dir_path}
constant S_MIDDLEWARES      = 14   -- sequence of handler_rid
constant S_STOP_SV          = 15   -- shared_var (0 = run, 1 = stop)
constant S_RUNNING_SV       = 16   -- shared_var (0 = stopped, 1 = listening)
constant S_BOUND_PORT_SV    = 17   -- shared_var (actual bound port)
constant S_LISTEN_SOCK      = 18   -- listening socket handle or 0
constant S_DEV_CACHE_MTX    = 19   -- mutex protecting dev cache & runner seq
constant S_DEV_CACHE_SV     = 20   -- shared_var holding dev compile cache list
constant S_DEV_SEQ_SV       = 21   -- shared_var monotonic counter for dev temp files

sequence g_servers = {}
integer g_embedded_routes_rid = -1

-- Per-worker read-only snapshot of active server config during web_start()
integer w_srv_mode = WEB_PROD
sequence w_pages_dir = ""
sequence w_static_dir = ""
atom w_max_body_bytes = DEFAULT_MAX_BODY_BYTES
atom w_max_upload_bytes = DEFAULT_MAX_UPLOAD_BYTES
sequence w_upload_tmp_dir = DEFAULT_UPLOAD_TMP_DIR
sequence w_cache_dir = DEFAULT_CACHE_DIR
sequence w_eui_path = "eui"
sequence w_routes = {}
sequence w_static_mounts = {}
sequence w_middlewares = {}
atom w_dev_cache_mtx = 0
atom w_dev_cache_sv = 0
atom w_dev_seq_sv = 0
atom w_job_chan = 0
atom w_stop_sv = 0

-- ============================================================================
-- Internal path & string helpers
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

function normalize_url_prefix(sequence prefix)
	sequence p = text:trim(norm_slashes(prefix))
	if length(p) = 0 then
		return "/"
	end if
	if p[1] != '/' then
		p = "/" & p
	end if
	while length(p) > 1 and p[$] = '/' do
		p = p[1 .. $ - 1]
	end while
	return p
end function

function split_path_segments(sequence path)
	sequence p = norm_slashes(path)
	sequence segs = {}
	integer n = length(p)
	integer i = 1
	while i <= n do
		while i <= n and p[i] = '/' do
			i += 1
		end while
		if i > n then
			exit
		end if
		integer j = i
		while j <= n and p[j] != '/' do
			j += 1
		end while
		segs = append(segs, p[i .. j - 1])
		i = j + 1
	end while
	return segs
end function

function has_traversal_segment(sequence path)
	if find(0, path) > 0 then
		return 1
	end if
	sequence segs = split_path_segments(path)
	for i = 1 to length(segs) do
		if equal(segs[i], "..") then
			return 1
		end if
	end for
	return 0
end function

function parse_nonneg_int(sequence s)
	sequence t = text:trim(s)
	if length(t) = 0 then
		return -1
	end if
	atom v = 0
	for i = 1 to length(t) do
		integer c = t[i]
		if c < '0' or c > '9' then
			return -1
		end if
		v = v * 10 + (c - '0')
	end for
	return v
end function

function status_reason(integer code)
	switch code do
		case 200 then return "OK"
		case 201 then return "Created"
		case 204 then return "No Content"
		case 301 then return "Moved Permanently"
		case 302 then return "Found"
		case 303 then return "See Other"
		case 304 then return "Not Modified"
		case 307 then return "Temporary Redirect"
		case 308 then return "Permanent Redirect"
		case 400 then return "Bad Request"
		case 401 then return "Unauthorized"
		case 403 then return "Forbidden"
		case 404 then return "Not Found"
		case 405 then return "Method Not Allowed"
		case 413 then return "Payload Too Large"
		case 431 then return "Request Header Fields Too Large"
		case 500 then return "Internal Server Error"
		case 502 then return "Bad Gateway"
		case 503 then return "Service Unavailable"
		case else return "OK"
	end switch
end function

function default_eui_path()
	object env_eui = getenv("WEB_EUI")
	if sequence(env_eui) and length(env_eui) > 0 then
		return env_eui
	end if
	sequence cmd = command_line()
	if length(cmd) >= 1 then
		sequence exe = cmd[1]
		sequence base = text:lower(filesys:filename(exe))
		if match("eui", base) = 1 then
			return exe
		end if
	end if
	ifdef WINDOWS then
		return "eui.exe"
	elsedef
		return "eui"
	end ifdef
end function

function quote_shell_arg(sequence s)
	sequence out = "\""
	for i = 1 to length(s) do
		integer c = s[i]
		if c = '"' then
			out &= "\\\""
		else
			out = append(out, c)
		end if
	end for
	out = append(out, '"')
	return out
end function

-- ============================================================================
-- Route matching & registration helpers
-- ============================================================================

function route_has_params(sequence segs)
	for i = 1 to length(segs) do
		if length(segs[i]) > 1 and segs[i][1] = ':' then
			return 1
		end if
	end for
	return 0
end function

function match_route_pattern(sequence segs, sequence req_segs)
	if length(segs) != length(req_segs) then
		return {0, {}}
	end if
	sequence captured = {}
	for i = 1 to length(segs) do
		sequence pat = segs[i]
		sequence act = req_segs[i]
		if length(pat) > 1 and pat[1] = ':' then
			captured = append(captured, {pat[2 .. $], act})
		elsif not equal(pat, act) then
			return {0, {}}
		end if
	end for
	return {1, captured}
end function

-- Returns `{found, handler_rid, params_map}`
function find_matching_route(sequence routes, sequence method, sequence path)
	sequence req_segs = split_path_segments(path)
	sequence norm_path = "/"
	if length(req_segs) > 0 then
		norm_path = ""
		for i = 1 to length(req_segs) do
			norm_path &= "/" & req_segs[i]
		end for
	end if

	-- Priority: (1) exact method + exact path, (2) "*" + exact path,
	--           (3) exact method + param route, (4) "*" + param route
	for pass = 1 to 4 do
		for i = 1 to length(routes) do
			sequence r = routes[i]
			sequence rm = r[1]
			sequence rpat = r[2]
			sequence rsegs = r[3]
			integer is_param = r[4]
			integer rid = r[5]

			integer method_ok = 0
			integer param_ok = 0
			switch pass do
				case 1 then
					method_ok = equal(rm, method)
					param_ok = (not is_param)
				case 2 then
					method_ok = equal(rm, "*")
					param_ok = (not is_param)
				case 3 then
					method_ok = equal(rm, method)
					param_ok = is_param
				case 4 then
					method_ok = equal(rm, "*")
					param_ok = is_param
			end switch

			if method_ok and param_ok then
				if not is_param then
					if equal(rpat, norm_path) then
						return {1, rid, map:new()}
					end if
				else
					sequence mr = match_route_pattern(rsegs, req_segs)
					if mr[1] then
						map:map pm = map:new()
						sequence caps = mr[2]
						for j = 1 to length(caps) do
							map:put(pm, caps[j][1], caps[j][2])
						end for
						return {1, rid, pm}
					end if
				end if
			end if
		end for
	end for

	return {0, -1, 0}
end function

-- ============================================================================
-- Query, form, cookie & header parsing
-- ============================================================================

function parse_kv_encoded(sequence raw, integer delim)
	map:map m = map:new()
	integer n = length(raw)
	integer i = 1
	while i <= n do
		integer amp = find(delim, raw, i)
		sequence pair = ""
		if amp > 0 then
			pair = raw[i .. amp - 1]
			i = amp + 1
		else
			pair = raw[i .. $]
			i = n + 1
		end if
		if length(pair) > 0 then
			integer eq = find('=', pair)
			if eq > 0 then
				sequence k = url_decode(pair[1 .. eq - 1])
				sequence v = url_decode(pair[eq + 1 .. $])
				map:put(m, k, v)
			else
				map:put(m, url_decode(pair), "")
			end if
		end if
	end while
	return m
end function

function parse_cookie_header(sequence header_val)
	map:map m = map:new()
	integer n = length(header_val)
	integer i = 1
	while i <= n do
		integer semi = find(';', header_val, i)
		sequence pair = ""
		if semi > 0 then
			pair = header_val[i .. semi - 1]
			i = semi + 1
		else
			pair = header_val[i .. $]
			i = n + 1
		end if
		pair = text:trim(pair)
		integer eq = find('=', pair)
		if eq > 0 then
			sequence k = text:trim(pair[1 .. eq - 1])
			sequence v = text:trim(pair[eq + 1 .. $])
			if length(k) > 0 then
				map:put(m, k, v)
			end if
		end if
	end while
	return m
end function

function etag_matches(sequence if_none_match, sequence etag)
	sequence inm = text:trim(if_none_match)
	if length(inm) = 0 then
		return 0
	end if
	if equal(inm, "*") then
		return 1
	end if
	sequence clean_etag = etag
	if length(clean_etag) > 2 and equal(clean_etag[1 .. 2], "W/") then
		clean_etag = clean_etag[3 .. $]
	end if

	integer n = length(inm)
	integer i = 1
	while i <= n do
		integer comma = find(',', inm, i)
		sequence tok = ""
		if comma > 0 then
			tok = text:trim(inm[i .. comma - 1])
			i = comma + 1
		else
			tok = text:trim(inm[i .. $])
			i = n + 1
		end if
		if length(tok) > 2 and equal(tok[1 .. 2], "W/") then
			tok = tok[3 .. $]
		end if
		if equal(tok, etag) or equal(tok, clean_etag) then
			return 1
		end if
	end while
	return 0
end function

-- ============================================================================
-- Socket I/O helpers
-- ============================================================================

function send_all(socket:socket sock, sequence data)
	integer total = length(data)
	integer sent_total = 0
	while sent_total < total do
		integer n = socket:send(sock, data[sent_total + 1 .. $])
		if n <= 0 then
			return 0
		end if
		sent_total += n
	end while
	return 1
end function

function recv_chunk(socket:socket sock, integer timeout_sec)
	sequence sel = socket:select({sock}, {}, {sock}, timeout_sec, 0)
	if length(sel) = 0 then
		return {-1, ""}
	end if
	if sel[1][socket:SELECT_IS_ERROR] and not sel[1][socket:SELECT_IS_READABLE] then
		return {0, ""}
	end if
	if not sel[1][socket:SELECT_IS_READABLE] then
		return {-1, ""}
	end if
	object data = socket:receive(sock)
	if atom(data) then
		return {0, ""}
	end if
	if length(data) = 0 then
		return {0, ""}
	end if
	return {1, data}
end function

function serialize_response(integer status, sequence headers, sequence cookies, sequence body, integer is_head = 0)
	sequence out = sprintf("HTTP/1.1 %d %s\r\n", {status, status_reason(status)})
	integer has_ctype = 0
	integer has_clen = 0
	integer has_conn = 0

	for i = 1 to length(headers) do
		sequence hname = headers[i][1]
		sequence hval = headers[i][2]
		sequence hlow = text:lower(hname)
		if equal(hlow, "content-type") then
			has_ctype = 1
		elsif equal(hlow, "content-length") then
			has_clen = 1
		elsif equal(hlow, "connection") then
			has_conn = 1
		end if
		out &= hname & ": " & hval & "\r\n"
	end for

	if status != 304 and status != 204 then
		if not has_ctype then
			out &= "Content-Type: text/html; charset=utf-8\r\n"
		end if
		if not has_clen then
			out &= sprintf("Content-Length: %d\r\n", length(body))
		end if
	else
		if not has_clen and status = 204 then
			out &= "Content-Length: 0\r\n"
		end if
	end if

	for i = 1 to length(cookies) do
		out &= "Set-Cookie: " & cookies[i] & "\r\n"
	end for

	if not has_conn then
		out &= "Connection: close\r\n"
	end if
	out &= "\r\n"

	if not is_head and status != 304 and status != 204 then
		out &= body
	end if
	return out
end function

procedure send_simple_response(socket:socket sock, integer status, sequence body, sequence ctype = "text/plain; charset=utf-8")
	sequence raw = serialize_response(status, {{"Content-Type", ctype}}, {}, body, 0)
	send_all(sock, raw)
end procedure

-- Read and parse a full HTTP/1.1 request from `sock`.
-- Returns `{ok, status_code, error_msg, req_map, tmp_paths}`.
function read_http_request(socket:socket sock, sequence client_ip, atom max_body_bytes, atom max_upload_bytes, sequence upload_tmp_dir)
	sequence buf = ""
	integer sep_pos = 0
	integer sep_len = 4

	while sep_pos = 0 do
		sequence rc = recv_chunk(sock, 5)
		if rc[1] <= 0 then
			return {0, 400, "connection closed before headers complete", 0, {}}
		end if
		buf &= rc[2]
		sep_pos = match("\r\n\r\n", buf)
		if sep_pos > 0 then
			sep_len = 4
		else
			integer lf_pos = match("\n\n", buf)
			if lf_pos > 0 then
				sep_pos = lf_pos
				sep_len = 2
			end if
		end if
		if sep_pos = 0 and length(buf) > MAX_HEADER_BYTES then
			return {0, 431, "request headers too large", 0, {}}
		end if
	end while

	sequence header_block = buf[1 .. sep_pos - 1]
	sequence body = ""
	if sep_pos + sep_len <= length(buf) then
		body = buf[sep_pos + sep_len .. $]
	end if

	-- Split header block into lines
	sequence lines = {}
	integer hlen = length(header_block)
	integer i = 1
	while i <= hlen do
		integer nl = find('\n', header_block, i)
		sequence line = ""
		if nl > 0 then
			line = header_block[i .. nl - 1]
			i = nl + 1
		else
			line = header_block[i .. $]
			i = hlen + 1
		end if
		if length(line) > 0 and line[$] = '\r' then
			line = line[1 .. $ - 1]
		end if
		lines = append(lines, line)
	end while

	if length(lines) = 0 then
		return {0, 400, "empty request", 0, {}}
	end if

	-- Parse request line: METHOD TARGET HTTP/1.x
	sequence req_line = text:trim(lines[1])
	integer sp1 = find(' ', req_line)
	if sp1 = 0 then
		return {0, 400, "malformed request line", 0, {}}
	end if
	integer sp2 = find(' ', req_line, sp1 + 1)
	if sp2 = 0 then
		return {0, 400, "malformed request line", 0, {}}
	end if
	sequence method = text:upper(req_line[1 .. sp1 - 1])
	sequence target = req_line[sp1 + 1 .. sp2 - 1]
	sequence version = text:trim(req_line[sp2 + 1 .. $])
	if length(method) = 0 or length(target) = 0 or match("HTTP/", version) != 1 then
		return {0, 400, "malformed request line", 0, {}}
	end if

	-- Parse headers
	map:map headers = map:new()
	for li = 2 to length(lines) do
		sequence line = lines[li]
		if length(line) = 0 then
			continue
		end if
		integer colon = find(':', line)
		if colon = 0 then
			return {0, 400, "malformed header", 0, {}}
		end if
		sequence hk = text:lower(text:trim(line[1 .. colon - 1]))
		sequence hv = text:trim(line[colon + 1 .. $])
		if length(hk) > 0 then
			map:put(headers, hk, hv)
		end if
	end for

	-- Content-Length body reading
	atom content_length = 0
	if map:has(headers, "content-length") then
		content_length = parse_nonneg_int(map:get(headers, "content-length", ""))
		if content_length < 0 then
			return {0, 400, "invalid Content-Length", 0, {}}
		end if
		if content_length > max_body_bytes then
			return {0, 413, sprintf("request body exceeds max_body_bytes (%d)", max_body_bytes), 0, {}}
		end if
	end if

	while length(body) < content_length do
		sequence rc = recv_chunk(sock, 10)
		if rc[1] <= 0 then
			return {0, 400, "truncated request body", 0, {}}
		end if
		body &= rc[2]
		if length(body) > max_body_bytes then
			return {0, 413, sprintf("request body exceeds max_body_bytes (%d)", max_body_bytes), 0, {}}
		end if
	end while
	if content_length >= 0 and length(body) > content_length then
		body = body[1 .. content_length]
	end if

	-- Split target into path and query string
	sequence raw_path = target
	sequence raw_query = ""
	integer qpos = find('?', target)
	if qpos > 0 then
		raw_path = target[1 .. qpos - 1]
		raw_query = target[qpos + 1 .. $]
	end if
	integer hash_pos = find('#', raw_path)
	if hash_pos > 0 then
		raw_path = raw_path[1 .. hash_pos - 1]
	end if
	sequence path = url_decode(raw_path)
	if length(path) = 0 then
		path = "/"
	end if

	map:map query_map = parse_kv_encoded(raw_query, '&')
	map:map cookie_map = parse_cookie_header(map:get(headers, "cookie", ""))
	map:map form_map = map:new()
	map:map files_map = map:new()
	sequence tmp_paths = {}

	sequence ctype = map:get(headers, "content-type", "")
	sequence ctype_low = text:lower(ctype)
	if match("multipart/form-data", ctype_low) > 0 then
		map:map mp = web_parse_multipart(ctype, body, max_upload_bytes, upload_tmp_dir)
		if not map:get(mp, "ok", 0) then
			sequence emsg = map:get(mp, "error", "invalid multipart payload")
			integer est = 400
			if match("max_upload_bytes", emsg) > 0 then
				est = 413
			end if
			return {0, est, emsg, 0, {}}
		end if
		form_map = map:get(mp, "form", map:new())
		files_map = map:get(mp, "files", map:new())
		tmp_paths = map:get(mp, "tmp_paths", {})
	elsif match("application/x-www-form-urlencoded", ctype_low) > 0 then
		form_map = parse_kv_encoded(body, '&')
	end if

	map:map req = map:new()
	map:put(req, "method", method)
	map:put(req, "path", path)
	map:put(req, "query", query_map)
	map:put(req, "form", form_map)
	map:put(req, "params", map:new())
	map:put(req, "headers", headers)
	map:put(req, "cookies", cookie_map)
	map:put(req, "body", body)
	map:put(req, "ip", client_ip)
	map:put(req, "uploads", files_map)

	return {1, 200, "", req, tmp_paths}
end function

-- ============================================================================
-- Static asset serving (WEB1 overlay first, then disk mounts)
-- ============================================================================

-- Returns `1` if request was handled as static asset, `0` otherwise.
function try_serve_static(socket:socket sock, map:map req)
	sequence method = map:get(req, "method", "GET")
	if not equal(method, "GET") and not equal(method, "HEAD") then
		return 0
	end if
	integer is_head = equal(method, "HEAD")
	sequence req_path = map:get(req, "path", "/")
	if has_traversal_segment(req_path) then
		return 0
	end if

	map:map headers = map:get(req, "headers", map:new())
	sequence inm = map:get(headers, "if-none-match", "")

	-- 1. Try loaded "WEB1" binary overlay first
	if web_overlay_is_loaded() then
		object meta = web_overlay_get_meta(req_path)
		if not equal(meta, 0) then
			sequence etag = map:get(meta, "etag", "")
			sequence mime = map:get(meta, "mime_type", "application/octet-stream")
			if etag_matches(inm, etag) then
				sequence raw304 = serialize_response(304, {{"ETag", etag}}, {}, "", 1)
				send_all(sock, raw304)
				return 1
			end if
			object asset = web_overlay_read(req_path)
			if not equal(asset, 0) then
				sequence bytes = map:get(asset, "bytes", "")
				sequence raw_ok = serialize_response(200, {
					{"Content-Type", mime},
					{"ETag", etag}
				}, {}, bytes, is_head)
				send_all(sock, raw_ok)
				return 1
			end if
		end if
	end if

	-- 2. Try disk mounts (explicit web_static + fallback static_dir)
	sequence mounts = w_static_mounts
	if length(w_static_dir) > 0 then
		mounts = append(mounts, {"/", w_static_dir})
	end if

	for i = 1 to length(mounts) do
		sequence prefix = mounts[i][1]
		sequence root_dir = norm_slashes(mounts[i][2])
		while length(root_dir) > 1 and root_dir[$] = '/' do
			root_dir = root_dir[1 .. $ - 1]
		end while

		sequence rel = ""
		integer matched = 0
		if equal(prefix, "/") then
			rel = req_path
			matched = 1
		elsif equal(req_path, prefix) then
			rel = ""
			matched = 1
		elsif length(req_path) > length(prefix) and equal(req_path[1 .. length(prefix)], prefix) and req_path[length(prefix) + 1] = '/' then
			rel = req_path[length(prefix) + 1 .. $]
			matched = 1
		end if

		if matched then
			while length(rel) > 0 and rel[1] = '/' do
				rel = rel[2 .. $]
			end while
			if length(rel) > 0 and not has_traversal_segment(rel) then
				sequence full = root_dir & "/" & rel
				if filesys:file_exists(full) then
					object info = filesys:dir(full)
					if sequence(info) and length(info) >= 1 and find('d', info[1][filesys:D_ATTRIBUTES]) = 0 then
						-- Verify canonical path stays inside root_dir
						sequence c_root = norm_slashes(filesys:canonical_path(root_dir, 1))
						sequence c_full = norm_slashes(filesys:canonical_path(full, 0))
						integer inside = 1
						if length(c_root) > 0 and length(c_full) > 0 then
							ifdef WINDOWS then
								c_root = text:lower(c_root)
								c_full = text:lower(c_full)
							end ifdef
							while length(c_root) > 1 and c_root[$] = '/' do
								c_root = c_root[1 .. $ - 1]
							end while
							inside = (length(c_full) > length(c_root) and equal(c_full[1 .. length(c_root)], c_root) and c_full[length(c_root) + 1] = '/')
						end if
						if inside then
							object bytes = io:read_file(full, io:BINARY_MODE)
							if sequence(bytes) then
								sequence etag = web_compute_etag(bytes)
								sequence mime = web_mime_type(full)
								if etag_matches(inm, etag) then
									sequence raw304 = serialize_response(304, {{"ETag", etag}}, {}, "", 1)
									send_all(sock, raw304)
									return 1
								end if
								sequence raw_ok = serialize_response(200, {
									{"Content-Type", mime},
									{"ETag", etag}
								}, {}, bytes, is_head)
								send_all(sock, raw_ok)
								return 1
							end if
						end if
					end if
				end if
			end if
		end if
	end for

	return 0
end function

-- ============================================================================
-- Isolated handler execution (used in WEB_PROD and explicit WEB_DEV routes)
-- ============================================================================

function run_isolated_dispatch(sequence mw_rids, integer handler_rid)
	for i = 1 to length(mw_rids) do
		call_proc(mw_rids[i], {})
		if web_ctx_is_ended() then
			exit
		end if
	end for
	if not web_ctx_is_ended() and handler_rid >= 0 then
		call_proc(handler_rid, {})
	end if
	-- Return plain Euphoria sequences (never std/map handles across threads!)
	map:map r = web_ctx_get_response()
	return {
		map:get(r, "status", 200),
		map:get(r, "headers", {}),
		map:get(r, "cookies", {}),
		map:get(r, "body", ""),
		web_session_export_current()
	}
end function

function dispatch_in_process(socket:socket sock, map:map req, integer handler_rid, map:map route_params)
	web_ctx_set_request(req)
	web_ctx_set_route_params(route_params)

	sequence tr = try_call(routine_id("run_isolated_dispatch"), {w_middlewares, handler_rid})
	web_ctx_cleanup_uploads()

	if tr[1] = TRY_OK then
		sequence res = tr[2]
		integer is_head = equal(map:get(req, "method", "GET"), "HEAD")
		sequence raw = serialize_response(res[1], res[2], res[3], res[4], is_head)
		send_all(sock, raw)
		return 1
	end if

	printf(2, "[WEB 500] %s %s -> %s\n", {
		map:get(req, "method", "GET"),
		map:get(req, "path", "/"),
		tr[2]
	})
	sequence err_msg = html_escape(tr[2])
	sequence body = "<!DOCTYPE html><html><head><title>500 Internal Server Error</title></head>" &
		"<body><h1>500 Internal Server Error</h1><pre>" & err_msg & "</pre></body></html>"
	send_simple_response(sock, 500, body, "text/html; charset=utf-8")
	return 1
end function

-- ============================================================================
-- WEB_DEV Hot-Reload via isolated `eui` subprocess
-- ============================================================================

function file_sig(sequence path)
	object info = filesys:dir(path)
	if atom(info) or length(info) = 0 then
		return {path, -1}
	end if
	sequence d = info[1]
	atom chash = 0
	object raw = io:read_file(path, io:BINARY_MODE)
	if sequence(raw) then
		chash = hash(raw, stdhash:HSIEH30)
	end if
	return {path, d[filesys:D_SIZE], d[filesys:D_YEAR], d[filesys:D_MONTH],
		d[filesys:D_DAY], d[filesys:D_HOUR], d[filesys:D_MINUTE], d[filesys:D_SECOND], chash}
end function

function collect_sigs(sequence eup_path, sequence includes)
	sequence sigs = {file_sig(eup_path)}
	for i = 1 to length(includes) do
		sigs = append(sigs, file_sig(includes[i]))
	end for
	return sigs
end function

function sigs_match(sequence old_sigs)
	for i = 1 to length(old_sigs) do
		sequence cur = file_sig(old_sigs[i][1])
		if not equal(cur, old_sigs[i]) then
			return 0
		end if
	end for
	return 1
end function

function resolve_dev_eup_path(sequence req_path)
	if length(w_pages_dir) = 0 or has_traversal_segment(req_path) then
		return ""
	end if
	sequence segs = split_path_segments(req_path)
	for i = 1 to length(segs) do
		if equal(text:lower(segs[i]), "partials") then
			return ""
		end if
		if length(segs[i]) > 0 and segs[i][1] = '_' then
			return ""
		end if
	end for

	sequence root = norm_slashes(w_pages_dir)
	while length(root) > 1 and root[$] = '/' do
		root = root[1 .. $ - 1]
	end while

	if length(segs) = 0 then
		sequence idx = root & "/index.eup"
		if filesys:file_exists(idx) then
			return idx
		end if
		return ""
	end if

	sequence rel = ""
	for i = 1 to length(segs) do
		if i > 1 then
			rel &= "/"
		end if
		rel &= segs[i]
	end for
	if length(rel) >= 4 and equal(text:lower(rel[$ - 3 .. $]), ".eup") then
		rel = rel[1 .. $ - 4]
	end if

	sequence cand1 = root & "/" & rel & ".eup"
	if filesys:file_exists(cand1) then
		return cand1
	end if
	sequence cand2 = root & "/" & rel & "/index.eup"
	if filesys:file_exists(cand2) then
		return cand2
	end if
	return ""
end function

function cache_slug(sequence eup_path)
	sequence out = ""
	for i = 1 to length(eup_path) do
		integer c = eup_path[i]
		if (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') then
			out = append(out, c)
		else
			out = append(out, '_')
		end if
	end for
	return out
end function

function ensure_dev_compiled(sequence eup_path)
	mutex_lock(w_dev_cache_mtx)
	sequence cache = shared_get(w_dev_cache_sv)
	for i = 1 to length(cache) do
		sequence ce = cache[i]
		if equal(ce[1], eup_path) then
			if filesys:file_exists(ce[2]) and sigs_match(ce[3]) then
				mutex_unlock(w_dev_cache_mtx)
				return {1, ce[2], ""}
			end if
			exit
		end if
	end for

	sequence native_cache = to_native_path(w_cache_dir)
	if not filesys:file_exists(native_cache) then
		filesys:create_directory(native_cache, 448, 1)
	end if
	sequence cache_e = norm_slashes(w_cache_dir) & "/dev_" & cache_slug(eup_path) & ".e"
	sequence tr = web_transpile_source(eup_path)
	if tr[1] = 0 then
		mutex_unlock(w_dev_cache_mtx)
		return {0, "", tr[2]}
	end if

	sequence includes = tr[3]
	if not web_transpile_file(eup_path, cache_e, "web_dev_page") then
		sequence emsg = web_compiler_last_error()
		mutex_unlock(w_dev_cache_mtx)
		return {0, "", emsg}
	end if

	sequence sigs = collect_sigs(eup_path, includes)
	integer updated = 0
	for i = 1 to length(cache) do
		if equal(cache[i][1], eup_path) then
			cache[i] = {eup_path, cache_e, sigs}
			updated = 1
			exit
		end if
	end for
	if not updated then
		cache = append(cache, {eup_path, cache_e, sigs})
	end if
	shared_set(w_dev_cache_sv, cache)
	mutex_unlock(w_dev_cache_mtx)
	return {1, cache_e, ""}
end function

function serialize_req_for_dev(map:map req)
	sequence files_pairs = {}
	map:map umap = map:get(req, "uploads", map:new())
	sequence upairs = map:pairs(umap)
	for i = 1 to length(upairs) do
		sequence field = upairs[i][1]
		sequence flist = upairs[i][2]
		sequence serialized_list = {}
		for j = 1 to length(flist) do
			serialized_list = append(serialized_list, map:pairs(flist[j]))
		end for
		files_pairs = append(files_pairs, {field, serialized_list})
	end for

	map:map cookies_map = map:get(req, "cookies", map:new())
	sequence sid = map:get(cookies_map, "WEB_SID", "")
	web_ctx_set_request(req)
	sequence sess_snap = web_session_export_current()
	sequence app_snap = web_app_export_all()

	return {
		map:get(req, "method", "GET"),
		map:get(req, "path", "/"),
		map:pairs(map:get(req, "query", map:new())),
		map:pairs(map:get(req, "form", map:new())),
		map:pairs(map:get(req, "params", map:new())),
		map:pairs(map:get(req, "headers", map:new())),
		map:pairs(cookies_map),
		map:get(req, "body", ""),
		map:get(req, "ip", "127.0.0.1"),
		files_pairs,
		sid,
		sess_snap[4],
		app_snap
	}
end function

function hex_decode_bytes(sequence s)
	integer n = floor(length(s) / 2)
	sequence out = repeat(0, n)
	for i = 1 to n do
		integer hi = s[i * 2 - 1]
		integer lo = s[i * 2]
		if hi >= '0' and hi <= '9' then hi -= '0'
		elsif hi >= 'a' and hi <= 'f' then hi = hi - 'a' + 10
		elsif hi >= 'A' and hi <= 'F' then hi = hi - 'A' + 10
		else hi = 0 end if
		if lo >= '0' and lo <= '9' then lo -= '0'
		elsif lo >= 'a' and lo <= 'f' then lo = lo - 'a' + 10
		elsif lo >= 'A' and lo <= 'F' then lo = lo - 'A' + 10
		else lo = 0 end if
		out[i] = hi * 16 + lo
	end for
	return out
end function

-- Map a line number in a transpiled `.e` file back to `{1, eup_file, eup_line}`
-- using `-- @eup:<file>:<line>` markers emitted by `web/compiler.e`.
function map_generated_line_to_eup(sequence cache_e, integer target_line)
	object raw = io:read_file(cache_e, io:BINARY_MODE)
	if atom(raw) or target_line < 1 then
		return {0, "", 0}
	end if

	sequence cur_file = ""
	integer cur_eup_line = 0
	integer line_no = 1
	integer n = length(raw)
	integer i = 1
	integer since_marker = 0

	while i <= n and line_no <= target_line do
		integer nl = find('\n', raw, i)
		sequence ln = ""
		if nl > 0 then
			ln = raw[i .. nl - 1]
			i = nl + 1
		else
			ln = raw[i .. $]
			i = n + 1
		end if
		if length(ln) > 0 and ln[$] = '\r' then
			ln = ln[1 .. $ - 1]
		end if

		sequence trimmed = text:trim(ln)
		if match("-- @eup:", trimmed) = 1 then
			sequence meta = trimmed[9 .. $]
			if match("begin-include:", meta) != 1 and match("end-include:", meta) != 1 then
				-- Use last ':' so Windows drive letters (C:/...) are preserved intact
				integer last_colon = 0
				for k = length(meta) to 1 by -1 do
					if meta[k] = ':' then
						last_colon = k
						exit
					end if
				end for
				if last_colon > 1 and last_colon < length(meta) then
					integer parsed_ln = parse_nonneg_int(meta[last_colon + 1 .. $])
					if parsed_ln > 0 then
						cur_file = meta[1 .. last_colon - 1]
						cur_eup_line = parsed_ln
						since_marker = -1
					end if
				end if
			end if
		elsif length(cur_file) > 0 then
			since_marker += 1
		end if

		line_no += 1
	end while

	if length(cur_file) > 0 and cur_eup_line > 0 then
		if since_marker < 0 then
			since_marker = 0
		end if
		return {1, cur_file, cur_eup_line + since_marker}
	end if
	return {0, "", 0}
end function

-- Prepend original `.eup` file:line location when a subprocess error references `cache_e`.
function translate_eup_error(sequence detail, sequence cache_e)
	sequence base_name = filesys:filename(cache_e)
	sequence hay = detail
	sequence needle = base_name & ":"
	ifdef WINDOWS then
		hay = text:lower(hay)
		needle = text:lower(needle)
	end ifdef

	integer pos = match(needle, hay)
	if pos = 0 then
		return detail
	end if
	integer num_start = pos + length(needle)
	integer num_end = num_start - 1
	while num_end + 1 <= length(detail) and detail[num_end + 1] >= '0' and detail[num_end + 1] <= '9' do
		num_end += 1
	end while
	if num_end < num_start then
		return detail
	end if

	integer gen_line = parse_nonneg_int(detail[num_start .. num_end])
	sequence mapped = map_generated_line_to_eup(cache_e, gen_line)
	if mapped[1] = 1 then
		sequence header = sprintf("WEB Error at %s:%d (mapped from %s:%d)\n\n", {
			mapped[2], mapped[3], base_name, gen_line
		})
		return header & detail
	end if
	return detail
end function

function dispatch_dev_eup(socket:socket sock, map:map req, sequence eup_path)
	sequence comp = ensure_dev_compiled(eup_path)
	if comp[1] = 0 then
		web_ctx_set_request(req)
		web_ctx_cleanup_uploads()
		sequence body = "<!DOCTYPE html><html><head><title>500 WEB Compile Error</title></head>" &
			"<body><h1>500 WEB Compile Error</h1><pre>" & html_escape(comp[3]) & "</pre></body></html>"
		send_simple_response(sock, 500, body, "text/html; charset=utf-8")
		return 1
	end if

	sequence cache_e = comp[2]
	atom seq_id = shared_add(w_dev_seq_sv, 1)
	sequence base_tmp = norm_slashes(w_cache_dir) & sprintf("/req_%d", seq_id)
	sequence ctx_file = base_tmp & ".ctx"
	sequence res_file = base_tmp & ".res"
	sequence run_file = base_tmp & ".ex"

	sequence dev_payload = serialize_req_for_dev(req)
	io:write_file(ctx_file, serialize:serialize(dev_payload), io:BINARY_MODE)

	sequence runner =
		"include std/io.e\n" &
		"include std/map.e\n" &
		"include std/serialize.e\n" &
		"include ext/web/http.e\n" &
		"include " & filesys:filename(cache_e) & "\n" &
		"constant HEX = \"0123456789abcdef\"\n" &
		"function to_hex(sequence s)\n" &
		"    sequence out = repeat('0', length(s) * 2)\n" &
		"    integer p = 1\n" &
		"    for i = 1 to length(s) do\n" &
		"        integer c = and_bits(s[i], #FF)\n" &
		"        out[p] = HEX[floor(c / 16) + 1]\n" &
		"        out[p + 1] = HEX[remainder(c, 16) + 1]\n" &
		"        p += 2\n" &
		"    end for\n" &
		"    return out\n" &
		"end function\n" &
		"function pairs_to_map(sequence pairs)\n" &
		"    map:map m = map:new()\n" &
		"    for i = 1 to length(pairs) do\n" &
		"        map:put(m, pairs[i][1], pairs[i][2])\n" &
		"    end for\n" &
		"    return m\n" &
		"end function\n" &
		"object raw = io:read_file(\"" & ctx_file & "\", io:BINARY_MODE)\n" &
		"sequence d_wrap = serialize:deserialize(raw)\n" &
		"sequence d = d_wrap[1]\n" &
		"map:map umap = map:new()\n" &
		"sequence udata = d[10]\n" &
		"for i = 1 to length(udata) do\n" &
		"    sequence field = udata[i][1]\n" &
		"    sequence flist = udata[i][2]\n" &
		"    sequence mlist = {}\n" &
		"    for j = 1 to length(flist) do\n" &
		"        mlist = append(mlist, pairs_to_map(flist[j]))\n" &
		"    end for\n" &
		"    map:put(umap, field, mlist)\n" &
		"end for\n" &
		"map:map req = map:new()\n" &
		"map:put(req, \"method\", d[1])\n" &
		"map:put(req, \"path\", d[2])\n" &
		"map:put(req, \"query\", pairs_to_map(d[3]))\n" &
		"map:put(req, \"form\", pairs_to_map(d[4]))\n" &
		"map:put(req, \"params\", pairs_to_map(d[5]))\n" &
		"map:put(req, \"headers\", pairs_to_map(d[6]))\n" &
		"map:put(req, \"cookies\", pairs_to_map(d[7]))\n" &
		"map:put(req, \"body\", d[8])\n" &
		"map:put(req, \"ip\", d[9])\n" &
		"map:put(req, \"uploads\", umap)\n" &
		"web_app_apply_all(d[13])\n" &
		"if length(d[11]) > 0 then\n" &
		"    web_session_apply(d[11], 0, d[12])\n" &
		"end if\n" &
		"web_ctx_set_request(req)\n" &
		"web_dev_page()\n" &
		"map:map res = web_ctx_get_response()\n" &
		"sequence pkt = {\n" &
		"    map:get(res, \"status\", 200),\n" &
		"    map:get(res, \"headers\", {}),\n" &
		"    map:get(res, \"cookies\", {}),\n" &
		"    map:get(res, \"body\", \"\"),\n" &
		"    web_session_export_current(),\n" &
		"    web_app_export_all()\n" &
		"}\n" &
		"io:write_file(\"" & res_file & "\", serialize:serialize(pkt), io:BINARY_MODE)\n"

	io:write_file(run_file, runner, io:BINARY_MODE)

	filesys:delete_file("ex.err")
	sequence cmd = quote_shell_arg(w_eui_path) & " -batch " & quote_shell_arg(run_file)
	sequence pr = process:process_run(cmd)
	integer rc = -1
	sequence out_data = ""
	sequence err_data = ""
	if pr[1] = process:PROC_OK then
		rc = pr[2]
		out_data = pr[3]
		err_data = pr[4]
	else
		err_data = pr[4]
	end if
	if rc != 0 and length(err_data) = 0 and length(out_data) = 0 then
		-- On Windows, eui.exe may print fatal runtime errors to the console instead of the stderr pipe
		object ex_err = io:read_file("ex.err", io:BINARY_MODE)
		if sequence(ex_err) and length(ex_err) > 0 then
			err_data = ex_err
		end if
	end if

	object res_data = io:read_file(res_file, io:BINARY_MODE)
	if atom(res_data) then res_data = "" end if

	filesys:delete_file(ctx_file)
	filesys:delete_file(res_file)
	filesys:delete_file(run_file)

	web_ctx_cleanup_uploads()

	if rc = 0 then
		sequence pkt = {}
		if length(res_data) > 0 then
			sequence pkt_wrap = serialize:deserialize(res_data)
			pkt = pkt_wrap[1]
		else
			integer mpos = match(DEV_RESULT_MARKER, out_data)
			if mpos > 0 then
				integer hex_start = mpos + length(DEV_RESULT_MARKER)
				integer nl = find('\n', out_data, hex_start)
				sequence hex_str = ""
				if nl > 0 then
					hex_str = out_data[hex_start .. nl - 1]
				else
					hex_str = out_data[hex_start .. $]
				end if
				hex_str = text:trim(hex_str)
				sequence pkt_wrap = serialize:deserialize(hex_decode_bytes(hex_str))
				pkt = pkt_wrap[1]
			end if
		end if
		if sequence(pkt) and length(pkt) >= 6 then
			sequence sess = pkt[5]
			web_session_apply(sess[1], sess[3], sess[4])
			web_app_apply_all(pkt[6])
			integer is_head = equal(map:get(req, "method", "GET"), "HEAD")
			sequence raw_http = serialize_response(pkt[1], pkt[2], pkt[3], pkt[4], is_head)
			send_all(sock, raw_http)
			return 1
		end if
	end if

	sequence detail = err_data
	if length(detail) = 0 then
		detail = out_data
	end if
	if length(detail) = 0 then
		detail = sprintf("WEB_DEV subprocess failed with exit code %d", rc)
	else
		detail = translate_eup_error(detail, cache_e)
	end if
	printf(2, "[WEB 500] %s %s -> %s\n", {
		map:get(req, "method", "GET"),
		map:get(req, "path", "/"),
		detail
	})
	sequence body500 = "<!DOCTYPE html><html><head><title>500 WEB Runtime Error</title></head>" &
		"<body><h1>500 WEB Runtime Error</h1><pre>" & html_escape(detail) & "</pre></body></html>"
	send_simple_response(sock, 500, body500, "text/html; charset=utf-8")
	return 1
end function

-- ============================================================================
-- Connection handler & worker pool
-- ============================================================================

procedure handle_client_connection(socket:socket sock, sequence client_ip)
	sequence parsed = read_http_request(sock, client_ip, w_max_body_bytes, w_max_upload_bytes, w_upload_tmp_dir)
	if parsed[1] = 0 then
		send_simple_response(sock, parsed[2], parsed[3])
		socket:close(sock)
		return
	end if

	map:map req = parsed[4]
	sequence method = map:get(req, "method", "GET")
	sequence path = map:get(req, "path", "/")

	-- 1. Check explicit / compiled routes
	sequence rm = find_matching_route(w_routes, method, path)
	if rm[1] then
		dispatch_in_process(sock, req, rm[2], rm[3])
		socket:close(sock)
		return
	end if

	-- 2. Check WEB_DEV hot-reload .eup page
	if w_srv_mode = WEB_DEV and length(w_pages_dir) > 0 then
		sequence eup_path = resolve_dev_eup_path(path)
		if length(eup_path) > 0 then
			dispatch_dev_eup(sock, req, eup_path)
			socket:close(sock)
			return
		end if
	end if

	-- 3. Check static assets (WEB1 overlay first, then disk mounts)
	if try_serve_static(sock, req) then
		web_ctx_set_request(req)
		web_ctx_cleanup_uploads()
		socket:close(sock)
		return
	end if

	-- 4. 404 Not Found
	web_ctx_set_request(req)
	web_ctx_cleanup_uploads()
	send_simple_response(sock, 404, "404 Not Found: " & path)
	socket:close(sock)
end procedure

procedure worker_loop()
	while 1 do
		sequence msg = chan_recv(w_job_chan)
		if msg[1] != CHAN_OK then
			exit
		end if
		sequence job = msg[2]
		handle_client_connection(job[1], job[2])
	end while
end procedure

-- ============================================================================
-- Public Server API
-- ============================================================================

--**
-- Create a new eu-web server instance configured by `config` (`std/map`).
-- Supported keys: `"host"` (`"127.0.0.1"`), `"port"` (`8080`), `"workers"`
-- (`0` = `thread_cpu_count()`), `"mode"` (optional override: defaults automatically
-- to `WEB_PROD` when compiled with `-D WEB_PROD_BUNDLE` and `WEB_DEV` otherwise),
-- `"pages_dir"`, `"static_dir"`, `"max_body_bytes"`, `"max_upload_bytes"`
-- (10 MiB), `"upload_tmp_dir"` (`"./tmp/uploads"`), `"cache_dir"` (`".eup_cache"`),
-- `"eui_path"`.
--
-- When built with `tools/web_build.ex` (`-D WEB_PROD_BUNDLE`), `web_create()`
-- automatically registers all compiled `.eup` routes from `routes_gen.e` so user
-- code requires no `ifdef` blocks; explicit `web_route()` calls made afterwards
-- override any embedded page.
public function web_create(map:map config)
	integer workers = map:get(config, "workers", 0)
	if workers <= 0 then
		workers = thread_cpu_count()
		if workers < 1 then
			workers = 1
		end if
	end if

	integer default_mode = WEB_DEV
	ifdef WEB_PROD_BUNDLE then
		default_mode = WEB_PROD
	end ifdef
	integer mode = map:get(config, "mode", default_mode)
	if mode != WEB_PROD then
		mode = WEB_DEV
	end if

	sequence eui_p = map:get(config, "eui_path", "")
	if length(eui_p) = 0 then
		eui_p = default_eui_path()
	end if

	sequence srv_rec = {
		map:get(config, "host", DEFAULT_HOST),
		map:get(config, "port", DEFAULT_PORT),
		workers,
		mode,
		map:get(config, "pages_dir", ""),
		map:get(config, "static_dir", ""),
		map:get(config, "max_body_bytes", DEFAULT_MAX_BODY_BYTES),
		map:get(config, "max_upload_bytes", DEFAULT_MAX_UPLOAD_BYTES),
		map:get(config, "upload_tmp_dir", DEFAULT_UPLOAD_TMP_DIR),
		map:get(config, "cache_dir", DEFAULT_CACHE_DIR),
		eui_p,
		{},                 -- routes
		{},                 -- static_mounts
		{},                 -- middlewares
		shared_create(0),   -- stop_sv
		shared_create(0),   -- running_sv
		shared_create(0),   -- bound_port_sv
		0,                  -- listen_sock
		mutex_create(),     -- dev_cache_mtx
		shared_create({}),  -- dev_cache_sv
		shared_create(0)    -- dev_seq_sv
	}

	g_servers = append(g_servers, srv_rec)
	integer srv_id = length(g_servers)

	-- Auto-register compiled .eup pages when built with tools/web_build.ex (-D WEB_PROD_BUNDLE)
	-- Explicit web_route() calls made after web_create() can override any embedded page.
	if g_embedded_routes_rid >= 0 then
		sequence embedded = call_func(g_embedded_routes_rid, {})
		for i = 1 to length(embedded) do
			web_route(srv_id, embedded[i][1], embedded[i][2], embedded[i][3])
		end for
	end if

	return srv_id
end function

--**
-- Register a route handler (`routine_id` of a 0-arg procedure) for `method`
-- (e.g. `"GET"`, `"POST"`, or `"*"`) and `path` (supports `:param` segments).
public procedure web_route(integer srv, sequence method, sequence path, integer handler_rid)
	if srv < 1 or srv > length(g_servers) then
		return
	end if
	sequence m = text:upper(text:trim(method))
	sequence p = normalize_url_prefix(path)
	sequence segs = split_path_segments(p)
	integer is_param = route_has_params(segs)
	sequence routes = g_servers[srv][S_ROUTES]

	for i = 1 to length(routes) do
		if equal(routes[i][1], m) and equal(routes[i][2], p) then
			routes[i][5] = handler_rid
			g_servers[srv][S_ROUTES] = routes
			return
		end if
	end for

	routes = append(routes, {m, p, segs, is_param, handler_rid})
	g_servers[srv][S_ROUTES] = routes
end procedure

--**
-- Mount a static directory at `url_prefix` (e.g. `"/css"` -> `"./public/css"`).
public procedure web_static(integer srv, sequence url_prefix, sequence dir_path)
	if srv < 1 or srv > length(g_servers) then
		return
	end if
	sequence p = normalize_url_prefix(url_prefix)
	sequence mounts = g_servers[srv][S_STATIC_MOUNTS]
	mounts = append(mounts, {p, dir_path})
	g_servers[srv][S_STATIC_MOUNTS] = mounts
end procedure

--**
-- Register a middleware (`routine_id` of a 0-arg procedure) executed before handlers.
public procedure web_use(integer srv, integer middleware_rid)
	if srv < 1 or srv > length(g_servers) then
		return
	end if
	g_servers[srv][S_MIDDLEWARES] = append(g_servers[srv][S_MIDDLEWARES], middleware_rid)
end procedure

--**
-- Signal a running server to perform a graceful shutdown.
public procedure web_stop(integer srv)
	if srv < 1 or srv > length(g_servers) then
		return
	end if
	shared_set(g_servers[srv][S_STOP_SV], 1)
end procedure

--**
-- Return `1` if the server is currently bound and accepting connections.
public function web_server_is_running(integer srv)
	if srv < 1 or srv > length(g_servers) then
		return 0
	end if
	return shared_get(g_servers[srv][S_RUNNING_SV])
end function

--**
-- Start the HTTP/1.1 accept loop and worker pool. Blocks until `web_stop(srv)`.
public procedure web_start(integer srv)
	if srv < 1 or srv > length(g_servers) then
		return
	end if

	sequence s = g_servers[srv]
	shared_set(s[S_STOP_SV], 0)
	thread_set_crash_policy(THREAD_CRASH_ISOLATE)

	-- Auto-load "WEB1" overlay when compiled with WEB_PROD_BUNDLE or detected in exe
	ifdef WEB_PROD_BUNDLE then
		web_overlay_load()
	elsedef
		if web_overlay_has() then
			web_overlay_load()
		end if
	end ifdef

	object listen_obj = socket:create(socket:AF_INET, socket:SOCK_STREAM, 0)
	if atom(listen_obj) then
		crash(sprintf("web_start: failed to create listening socket (error %d)", listen_obj))
	end if
	socket:socket listen_sock = listen_obj
	socket:set_option(listen_sock, socket:SOL_SOCKET, socket:SO_REUSEADDR, 1)

	integer bind_rc = socket:bind(listen_sock, s[S_HOST], s[S_PORT])
	if bind_rc != socket:OK then
		socket:close(listen_sock)
		crash(sprintf("web_start: failed to bind %s:%d (error %d)", {s[S_HOST], s[S_PORT], bind_rc}))
	end if

	integer listen_rc = socket:listen(listen_sock, 128)
	if listen_rc != socket:OK then
		socket:close(listen_sock)
		crash(sprintf("web_start: failed to listen on %s:%d (error %d)", {s[S_HOST], s[S_PORT], listen_rc}))
	end if

	integer bound_port = s[S_PORT]
	object local_ep = socket:local_address(listen_sock)
	if sequence(local_ep) and length(local_ep) >= 2 and atom(local_ep[2]) and local_ep[2] > 0 then
		bound_port = local_ep[2]
	end if

	-- Populate worker snapshot variables BEFORE spawning threads
	w_srv_mode = s[S_MODE]
	w_pages_dir = s[S_PAGES_DIR]
	w_static_dir = s[S_STATIC_DIR]
	w_max_body_bytes = s[S_MAX_BODY_BYTES]
	w_max_upload_bytes = s[S_MAX_UPLOAD_BYTES]
	w_upload_tmp_dir = s[S_UPLOAD_TMP_DIR]
	w_cache_dir = s[S_CACHE_DIR]
	w_eui_path = s[S_EUI_PATH]
	w_routes = s[S_ROUTES]
	w_static_mounts = s[S_STATIC_MOUNTS]
	w_middlewares = s[S_MIDDLEWARES]
	w_dev_cache_mtx = s[S_DEV_CACHE_MTX]
	w_dev_cache_sv = s[S_DEV_CACHE_SV]
	w_dev_seq_sv = s[S_DEV_SEQ_SV]
	w_stop_sv = s[S_STOP_SV]

	integer num_workers = s[S_WORKERS]
	w_job_chan = chan_create(num_workers * 16 + 32)
	sequence worker_tids = repeat(0, num_workers)
	for i = 1 to num_workers do
		worker_tids[i] = thread_create(routine_id("worker_loop"), {}, 1)
	end for

	g_servers[srv][S_LISTEN_SOCK] = listen_sock
	shared_set(s[S_BOUND_PORT_SV], bound_port)
	shared_set(s[S_RUNNING_SV], 1)

	-- Accept loop (poll every 100ms for responsive graceful shutdown)
	while not shared_get(w_stop_sv) do
		sequence sel = socket:select({listen_sock}, {}, {}, 0, 100000)
		if length(sel) > 0 and sel[1][socket:SELECT_IS_READABLE] then
			object accepted = socket:accept(listen_sock)
			if sequence(accepted) and length(accepted) >= 2 then
				integer sr = chan_send(w_job_chan, {accepted[1], accepted[2]})
				if sr != CHAN_OK then
					socket:close(accepted[1])
				end if
			end if
		end if
	end while

	shared_set(s[S_RUNNING_SV], 0)
	socket:close(listen_sock)
	g_servers[srv][S_LISTEN_SOCK] = 0

	chan_close(w_job_chan)
	for i = 1 to num_workers do
		thread_join(worker_tids[i])
	end for
	chan_destroy(w_job_chan)
	w_job_chan = 0
end procedure

ifdef WEB_PROD_BUNDLE then
	include routes_gen.e
	g_embedded_routes_rid = routine_id("web_get_embedded_routes")
end ifdef
