--**
-- Safe `multipart/form-data` parser with configurable `max_upload_bytes`,
-- filename sanitization via `esp_safe_filename()`, collision-free temp file
-- creation in `upload_tmp_dir`, and cleanup helpers.

namespace esp_multipart

include std/map.e
include std/text.e
include std/io.e
include std/filesys.e
include std/thread.e

include ext/esp/http.e

constant DEFAULT_MAX_UPLOAD_BYTES = 10485760   -- 10 MiB

-- Shared monotonic counter for collision-free temporary upload names
atom g_tmp_seq = shared_create(0)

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

function make_error(sequence msg)
	map:map res = map:new()
	map:put(res, "ok", 0)
	map:put(res, "error", msg)
	map:put(res, "form", map:new())
	map:put(res, "files", map:new())
	map:put(res, "tmp_paths", {})
	return res
end function

function make_tmp_upload_path(sequence upload_tmp_dir)
	atom seq_num = shared_add(g_tmp_seq, 1)
	atom tid = thread_self()
	atom ts = floor(time() * 1000000)
	sequence dir_clean = norm_slashes(upload_tmp_dir)
	while length(dir_clean) > 1 and dir_clean[$] = '/' do
		dir_clean = dir_clean[1 .. $ - 1]
	end while
	return sprintf("%s/esp_up_t%d_%.0f_%d.tmp", {dir_clean, tid, ts, seq_num})
end function

-- Extract a header parameter value (e.g. `name="..."` or `filename=...`).
-- Returns `{1, value}` if found, or `{0, ""}`.
function parse_header_param(sequence header_val, sequence param_name)
	sequence lower_val = text:lower(header_val)
	sequence lower_name = text:lower(param_name)
	integer n = length(header_val)
	integer plen = length(lower_name)
	integer pos = 1

	while pos <= n do
		integer idx = match(lower_name, lower_val, pos)
		if idx = 0 then
			return {0, ""}
		end if
		-- Ensure match starts at a parameter boundary (start, ';', or whitespace)
		integer prev_ok = (idx = 1)
		if not prev_ok then
			integer pc = lower_val[idx - 1]
			prev_ok = (pc = ';' or pc = ' ' or pc = '\t')
		end if
		integer after = idx + plen
		while after <= n and (header_val[after] = ' ' or header_val[after] = '\t') do
			after += 1
		end while
		if prev_ok and after <= n and header_val[after] = '=' then
			after += 1
			while after <= n and (header_val[after] = ' ' or header_val[after] = '\t') do
				after += 1
			end while
			if after > n then
				return {1, ""}
			end if
			if header_val[after] = '"' then
				after += 1
				sequence val = ""
				while after <= n do
					integer c = header_val[after]
					if c = '\\' and after < n then
						val = append(val, header_val[after + 1])
						after += 2
					elsif c = '"' then
						exit
					else
						val = append(val, c)
						after += 1
					end if
				end while
				return {1, val}
			else
				integer semi = find(';', header_val, after)
				if semi = 0 then
					return {1, text:trim(header_val[after .. $])}
				else
					return {1, text:trim(header_val[after .. semi - 1])}
				end if
			end if
		end if
		pos = idx + 1
	end while

	return {0, ""}
end function

-- Find next boundary delimiter starting at or after `search_from`.
-- Returns `{delim_start, body_end, is_closing}` where:
--   `delim_start` = start of `\r\n--boundary` (or `--boundary` if at start of raw_body)
--   `body_end` = index where the next part's headers begin (for non-closing boundary)
--   `is_closing` = 1 if `--boundary--`
-- Returns `{0, 0, 0}` if not found.
function find_boundary(sequence raw_body, sequence marker, integer search_from, integer allow_leading)
	integer n = length(raw_body)
	integer mlen = length(marker)
	integer pos = search_from

	while pos <= n do
		integer idx = match(marker, raw_body, pos)
		if idx = 0 then
			return {0, 0, 0}
		end if

		integer line_ok = 0
		integer delim_start = idx
		if idx = 1 and allow_leading then
			line_ok = 1
		elsif idx >= 3 and raw_body[idx - 2] = '\r' and raw_body[idx - 1] = '\n' then
			line_ok = 1
			delim_start = idx - 2
		elsif idx >= 2 and raw_body[idx - 1] = '\n' then
			line_ok = 1
			delim_start = idx - 1
		end if

		if line_ok then
			integer after = idx + mlen
			if after + 1 <= n and raw_body[after] = '-' and raw_body[after + 1] = '-' then
				return {delim_start, after + 2, 1}
			elsif after + 1 <= n and raw_body[after] = '\r' and raw_body[after + 1] = '\n' then
				return {delim_start, after + 2, 0}
			elsif after <= n and raw_body[after] = '\n' then
				return {delim_start, after + 1, 0}
			elsif after > n then
				return {delim_start, after, 1}
			end if
		end if

		pos = idx + 1
	end while

	return {0, 0, 0}
end function

-- Split a part into `{headers_map, payload_bytes}` supporting CRLF or LF.
function split_part_headers(sequence part)
	integer sep_len = 4
	integer sep_pos = match("\r\n\r\n", part)
	if sep_pos = 0 then
		sep_pos = match("\n\n", part)
		sep_len = 2
	end if

	map:map hdrs = map:new()
	if sep_pos = 0 then
		return {0, hdrs, ""}
	end if

	sequence raw_hdrs = part[1 .. sep_pos - 1]
	sequence payload = ""
	if sep_pos + sep_len <= length(part) then
		payload = part[sep_pos + sep_len .. $]
	end if

	integer hlen = length(raw_hdrs)
	integer i = 1
	while i <= hlen do
		integer nl = find('\n', raw_hdrs, i)
		sequence line = ""
		if nl > 0 then
			line = raw_hdrs[i .. nl - 1]
			i = nl + 1
		else
			line = raw_hdrs[i .. $]
			i = hlen + 1
		end if
		if length(line) > 0 and line[$] = '\r' then
			line = line[1 .. $ - 1]
		end if
		integer colon = find(':', line)
		if colon > 0 then
			sequence k = text:lower(text:trim(line[1 .. colon - 1]))
			sequence v = text:trim(line[colon + 1 .. $])
			map:put(hdrs, k, v)
		end if
	end while

	return {1, hdrs, payload}
end function

-- ============================================================================
-- Public API
-- ============================================================================

--**
-- Delete all temporary file paths in `paths` that still exist on disk.
public procedure esp_multipart_cleanup_paths(sequence paths)
	for i = 1 to length(paths) do
		if filesys:file_exists(paths[i]) then
			filesys:delete_file(paths[i])
		end if
	end for
end procedure

--**
-- Extract the `boundary` parameter from a `multipart/form-data` `Content-Type` header.
-- Returns `""` if missing or not multipart.
public function esp_extract_boundary(sequence content_type)
	if match("multipart/form-data", text:lower(content_type)) = 0 then
		return ""
	end if
	sequence res = parse_header_param(content_type, "boundary")
	if res[1] = 0 then
		return ""
	end if
	return text:trim(res[2])
end function

--**
-- Parse a `multipart/form-data` request body safely.
-- Uploaded files are written to `upload_tmp_dir` with sanitized filenames and
-- checked against `max_upload_bytes` (default 10 MiB). On error or limit
-- overflow, any temporary files created during parsing are removed automatically.
--
-- Returns a `map` with keys: `"ok"`, `"error"`, `"form"`, `"files"`, `"tmp_paths"`.
public function esp_parse_multipart(
	sequence content_type,
	sequence raw_body,
	atom max_upload_bytes = DEFAULT_MAX_UPLOAD_BYTES,
	sequence upload_tmp_dir = "./tmp/uploads"
)
	sequence boundary = esp_extract_boundary(content_type)
	if length(boundary) = 0 then
		return make_error("missing or invalid multipart boundary")
	end if
	if max_upload_bytes <= 0 then
		max_upload_bytes = DEFAULT_MAX_UPLOAD_BYTES
	end if

	sequence marker = "--" & boundary
	sequence first = find_boundary(raw_body, marker, 1, 1)
	if first[1] = 0 then
		return make_error("opening multipart boundary not found")
	end if
	if first[3] = 1 then
		-- Empty multipart body (`--boundary--`)
		map:map empty_res = map:new()
		map:put(empty_res, "ok", 1)
		map:put(empty_res, "error", "")
		map:put(empty_res, "form", map:new())
		map:put(empty_res, "files", map:new())
		map:put(empty_res, "tmp_paths", {})
		return empty_res
	end if

	map:map form_map = map:new()
	map:map files_map = map:new()
	sequence tmp_paths = {}
	atom total_upload_bytes = 0
	integer part_start = first[2]
	integer dir_ready = 0

	while 1 do
		sequence next_b = find_boundary(raw_body, marker, part_start, 0)
		if next_b[1] = 0 then
			esp_multipart_cleanup_paths(tmp_paths)
			return make_error("unterminated multipart body")
		end if

		sequence part_bytes = ""
		if next_b[1] > part_start then
			part_bytes = raw_body[part_start .. next_b[1] - 1]
		end if

		sequence parsed = split_part_headers(part_bytes)
		if parsed[1] = 0 then
			esp_multipart_cleanup_paths(tmp_paths)
			return make_error("malformed multipart part headers")
		end if

		map:map phdrs = parsed[2]
		sequence payload = parsed[3]
		sequence disp = map:get(phdrs, "content-disposition", "")
		sequence name_r = parse_header_param(disp, "name")
		if name_r[1] = 0 or length(name_r[2]) = 0 then
			esp_multipart_cleanup_paths(tmp_paths)
			return make_error("multipart part missing field name")
		end if
		sequence field_name = name_r[2]
		sequence fname_r = parse_header_param(disp, "filename")

		if fname_r[1] = 1 then
			-- File upload part (skip empty browser filename="")
			sequence raw_fname = fname_r[2]
			if length(raw_fname) > 0 then
				atom sz = length(payload)
				if sz > max_upload_bytes or (total_upload_bytes + sz) > max_upload_bytes then
					esp_multipart_cleanup_paths(tmp_paths)
					return make_error(sprintf("upload exceeds max_upload_bytes (%d)", max_upload_bytes))
				end if

				if not dir_ready then
					sequence native_dir = to_native_path(upload_tmp_dir)
					if not filesys:file_exists(native_dir) then
						filesys:create_directory(native_dir, 448, 1)
					end if
					dir_ready = 1
				end if

				sequence tmp_path = to_native_path(make_tmp_upload_path(upload_tmp_dir))
				integer wr = io:write_file(tmp_path, payload, io:BINARY_MODE)
				if wr = -1 then
					esp_multipart_cleanup_paths(tmp_paths)
					return make_error("failed to write temp upload file: " & tmp_path)
				end if

				tmp_paths = append(tmp_paths, tmp_path)
				total_upload_bytes += sz

				sequence safe_name = esp_safe_filename(raw_fname)
				sequence part_ctype = map:get(phdrs, "content-type", "application/octet-stream")

				map:map file_info = map:new()
				map:put(file_info, "filename", safe_name)
				map:put(file_info, "content_type", part_ctype)
				map:put(file_info, "size", sz)
				map:put(file_info, "tmp_path", tmp_path)

				sequence existing = map:get(files_map, field_name, {})
				existing = append(existing, file_info)
				map:put(files_map, field_name, existing)
			end if
		else
			-- Regular text form field
			map:put(form_map, field_name, payload)
		end if

		if next_b[3] = 1 then
			exit
		end if
		part_start = next_b[2]
	end while

	map:map res = map:new()
	map:put(res, "ok", 1)
	map:put(res, "error", "")
	map:put(res, "form", form_map)
	map:put(res, "files", files_map)
	map:put(res, "tmp_paths", tmp_paths)
	return res
end function
