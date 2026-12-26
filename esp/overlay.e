--****
-- == ESP Binary Overlay Packager & Reader (`"ESP1"`)
--
-- Appends static assets from `public/` to the end of a compiled executable and
-- loads them back at runtime with lock-free `shared_freeze()` storage for small
-- files and on-demand `seek` reads for large files.
--
-- Overlay layout at EOF:
-- 1. Concatenated raw contents of all files in `public/`
-- 2. Serialized index table:
--    - `u32 LE` entry_count
--    - per entry: `u32 url_len`, `url_bytes`, `u64 offset`, `u64 size`,
--                 `u32 mime_len`, `mime_bytes`, `u32 etag_len`, `etag_bytes`
-- 3. Fixed 16-byte footer:
--    - 4 bytes magic: `"ESP1"`
--    - 8 bytes LE: `overlay_start_offset` (absolute offset in executable)
--    - 4 bytes LE: `index_size` (byte length of index table before footer)
--

namespace esp_overlay

include std/io.e
include std/filesys.e
include std/text.e
include std/hash.e
include std/map.e
include std/thread.e

public constant ESP_OVERLAY_MAGIC = "ESP1"
public constant ESP_OVERLAY_FOOTER_SIZE = 16
constant DEFAULT_FREEZE_THRESHOLD = 262144   -- 256 KiB

-- Runtime state (loaded on main thread before spawning workers)
integer g_loaded = 0
sequence g_exe_path = ""
atom g_overlay_start = 0
sequence g_entries = {}        -- {url_path, rel_offset, size, mime_type, etag, frozen_handle}
map:map g_entry_index = map:new() -- url_path -> 1-based index in g_entries
atom g_freeze_threshold = DEFAULT_FREEZE_THRESHOLD
sequence g_last_error = ""

-- Entry tuple indices
constant E_URL    = 1
constant E_OFFSET = 2
constant E_SIZE   = 3
constant E_MIME   = 4
constant E_ETAG   = 5
constant E_FROZEN = 6

-- ============================================================================
-- Endian-safe integer serialization (pure Euphoria, thread-safe, 64-bit clean)
-- ============================================================================

function u32_to_le(atom val)
	sequence b = repeat(0, 4)
	atom v = floor(val)
	for i = 1 to 4 do
		b[i] = remainder(v, 256)
		v = floor(v / 256)
	end for
	return b
end function

function le_to_u32(sequence b, integer pos = 1)
	atom v = 0
	atom mult = 1
	for i = 0 to 3 do
		v += b[pos + i] * mult
		mult *= 256
	end for
	return v
end function

function u64_to_le(atom val)
	sequence b = repeat(0, 8)
	atom v = floor(val)
	for i = 1 to 8 do
		b[i] = remainder(v, 256)
		v = floor(v / 256)
	end for
	return b
end function

function le_to_u64(sequence b, integer pos = 1)
	atom v = 0
	atom mult = 1
	for i = 0 to 7 do
		v += b[pos + i] * mult
		mult *= 256
	end for
	return v
end function

function norm_slashes(sequence path)
	sequence out = path
	for i = 1 to length(out) do
		if out[i] = '\\' then
			out[i] = '/'
		end if
	end for
	return out
end function

function get_open_file_size(integer fn)
	if io:seek(fn, -1) != 0 then
		return -1
	end if
	return io:where(fn)
end function

function collect_public_files(sequence root_dir, sequence rel_prefix)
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
			results &= collect_public_files(full, rel)
		else
			results = append(results, {"/" & norm_slashes(rel), full})
		end if
	end for
	return results
end function

function sort_files(sequence list)
	sequence out = list
	for i = 2 to length(out) do
		sequence item = out[i]
		integer j = i - 1
		while j >= 1 and eu:compare(out[j][1], item[1]) > 0 do
			out[j + 1] = out[j]
			j -= 1
		end while
		out[j + 1] = item
	end for
	return out
end function

function parse_footer(integer fn, atom file_size)
	if file_size < ESP_OVERLAY_FOOTER_SIZE then
		return {0, "file smaller than ESP1 footer"}
	end if
	if io:seek(fn, file_size - ESP_OVERLAY_FOOTER_SIZE) != 0 then
		return {0, "seek to footer failed"}
	end if
	sequence footer = io:get_bytes(fn, ESP_OVERLAY_FOOTER_SIZE)
	if length(footer) != ESP_OVERLAY_FOOTER_SIZE then
		return {0, "short footer read"}
	end if
	if not equal(footer[1 .. 4], ESP_OVERLAY_MAGIC) then
		return {0, "ESP1 magic not found"}
	end if
	atom overlay_start = le_to_u64(footer, 5)
	atom index_size = le_to_u32(footer, 13)
	atom index_pos = file_size - ESP_OVERLAY_FOOTER_SIZE - index_size
	if overlay_start > index_pos or index_pos < 0 or index_size < 4 then
		return {0, "corrupt ESP1 footer bounds"}
	end if
	return {1, overlay_start, index_size, index_pos}
end function

function read_u32_from(sequence buf, integer pos)
	if pos < 1 or pos + 3 > length(buf) then
		return {-1, pos}
	end if
	return {le_to_u32(buf, pos), pos + 4}
end function

function read_u64_from(sequence buf, integer pos)
	if pos < 1 or pos + 7 > length(buf) then
		return {-1, pos}
	end if
	return {le_to_u64(buf, pos), pos + 8}
end function

function read_str_from(sequence buf, integer pos)
	sequence lr = read_u32_from(buf, pos)
	if lr[1] < 0 then
		return {0, "", pos}
	end if
	atom slen = lr[1]
	integer spos = lr[2]
	if spos + slen - 1 > length(buf) then
		return {0, "", pos}
	end if
	if slen = 0 then
		return {1, "", spos}
	end if
	return {1, buf[spos .. spos + slen - 1], spos + slen}
end function

-- ============================================================================
-- Public utilities
-- ============================================================================

--**
-- Return the last overlay error message.
public function esp_overlay_last_error()
	return g_last_error
end function

--**
-- Set the maximum file size (in bytes) eligible for `shared_freeze()` caching.
public procedure esp_overlay_set_freeze_threshold(atom max_bytes)
	if max_bytes < 0 then
		max_bytes = 0
	end if
	g_freeze_threshold = max_bytes
end procedure

--**
-- Determine MIME type from a file path or URL extension.
public function esp_mime_type(sequence path)
	sequence ext = text:lower(filesys:fileext(path))
	switch ext do
		case "html", "htm" then return "text/html; charset=utf-8"
		case "css" then return "text/css; charset=utf-8"
		case "js", "mjs" then return "application/javascript; charset=utf-8"
		case "json" then return "application/json; charset=utf-8"
		case "xml" then return "application/xml; charset=utf-8"
		case "txt" then return "text/plain; charset=utf-8"
		case "csv" then return "text/csv; charset=utf-8"
		case "svg" then return "image/svg+xml"
		case "png" then return "image/png"
		case "jpg", "jpeg" then return "image/jpeg"
		case "gif" then return "image/gif"
		case "webp" then return "image/webp"
		case "ico" then return "image/x-icon"
		case "woff" then return "font/woff"
		case "woff2" then return "font/woff2"
		case "ttf" then return "font/ttf"
		case "otf" then return "font/otf"
		case "pdf" then return "application/pdf"
		case "wasm" then return "application/wasm"
		case "mp3" then return "audio/mpeg"
		case "mp4" then return "video/mp4"
		case "webm" then return "video/webm"
		case else return "application/octet-stream"
	end switch
end function

--**
-- Compute a deterministic quoted HTTP `ETag` for raw file bytes.
public function esp_compute_etag(sequence bytes)
	atom h1 = hash(bytes, stdhash:HSIEH30)
	atom h2 = hash(bytes, stdhash:ADLER32)
	return sprintf("\"%08x%08x-%x\"", {
		and_bits(h1, #FFFFFFFF),
		and_bits(h2, #FFFFFFFF),
		length(bytes)
	})
end function

-- ============================================================================
-- Packager
-- ============================================================================

--**
-- Append all files inside `public_dir` plus index and 16-byte `"ESP1"` footer
-- to the end of `exe_path`. Returns `1` on success, `0` on failure.
public function esp_overlay_pack(sequence exe_path, sequence public_dir)
	g_last_error = ""
	if not filesys:file_exists(exe_path) then
		g_last_error = "target file not found: " & exe_path
		return 0
	end if
	if not filesys:file_exists(public_dir) then
		g_last_error = "public_dir not found: " & public_dir
		return 0
	end if

	sequence files = sort_files(collect_public_files(public_dir, ""))

	integer fn = open(exe_path, "ub")
	if fn = -1 then
		g_last_error = "failed to open target for append: " & exe_path
		return 0
	end if

	atom overlay_start = get_open_file_size(fn)
	if overlay_start < 0 then
		close(fn)
		g_last_error = "failed to seek to end of target: " & exe_path
		return 0
	end if
	if io:seek(fn, overlay_start) != 0 then
		close(fn)
		g_last_error = "failed to position at EOF: " & exe_path
		return 0
	end if

	sequence index_buf = u32_to_le(length(files))
	atom rel_offset = 0

	for i = 1 to length(files) do
		sequence url_path = files[i][1]
		sequence full_path = files[i][2]
		object bytes = io:read_file(full_path, io:BINARY_MODE)
		if atom(bytes) then
			close(fn)
			g_last_error = "failed to read asset: " & full_path
			return 0
		end if

		atom sz = length(bytes)
		sequence mime = esp_mime_type(url_path)
		sequence etag = esp_compute_etag(bytes)

		if sz > 0 then
			puts(fn, bytes)
		end if

		index_buf &= u32_to_le(length(url_path)) & url_path
		index_buf &= u64_to_le(rel_offset)
		index_buf &= u64_to_le(sz)
		index_buf &= u32_to_le(length(mime)) & mime
		index_buf &= u32_to_le(length(etag)) & etag

		rel_offset += sz
	end for

	atom index_size = length(index_buf)
	puts(fn, index_buf)

	sequence footer = ESP_OVERLAY_MAGIC & u64_to_le(overlay_start) & u32_to_le(index_size)
	puts(fn, footer)
	close(fn)
	return 1
end function

-- ============================================================================
-- Runtime reader
-- ============================================================================

--**
-- Return `1` if `exe_path` contains a structurally valid `"ESP1"` footer.
public function esp_overlay_has(sequence exe_path = "")
	sequence target = exe_path
	if length(target) = 0 then
		sequence cmd = command_line()
		if length(cmd) >= 1 then
			target = cmd[1]
		end if
	end if
	if length(target) = 0 or not filesys:file_exists(target) then
		return 0
	end if

	integer fn = open(target, "rb")
	if fn = -1 then
		return 0
	end if
	atom fsz = get_open_file_size(fn)
	sequence ft = parse_footer(fn, fsz)
	close(fn)
	return ft[1]
end function

--**
-- Unload any currently loaded overlay and release its `shared_freeze()` handles.
public procedure esp_overlay_unload()
	for i = 1 to length(g_entries) do
		atom fz = g_entries[i][E_FROZEN]
		if fz != 0 then
			frozen_destroy(fz)
		end if
	end for
	g_loaded = 0
	g_exe_path = ""
	g_overlay_start = 0
	g_entries = {}
	map:clear(g_entry_index)
end procedure

--**
-- Load the `"ESP1"` overlay table from `exe_path` (defaults to `command_line()[1]`).
-- Files at or below the freeze threshold are stored in `shared_freeze()` for
-- lock-free reads across all worker threads; larger files are read via `seek`.
-- Returns `1` on success, `0` if absent or corrupt (check `esp_overlay_last_error()`).
public function esp_overlay_load(sequence exe_path = "")
	g_last_error = ""
	esp_overlay_unload()

	sequence target = exe_path
	if length(target) = 0 then
		sequence cmd = command_line()
		if length(cmd) >= 1 then
			target = cmd[1]
		end if
	end if
	if length(target) = 0 or not filesys:file_exists(target) then
		g_last_error = "overlay target file not found"
		return 0
	end if

	integer fn = open(target, "rb")
	if fn = -1 then
		g_last_error = "failed to open overlay file: " & target
		return 0
	end if

	atom fsz = get_open_file_size(fn)
	sequence ft = parse_footer(fn, fsz)
	if ft[1] = 0 then
		close(fn)
		g_last_error = ft[2]
		return 0
	end if

	atom overlay_start = ft[2]
	atom index_size = ft[3]
	atom index_pos = ft[4]
	atom data_span = index_pos - overlay_start

	if io:seek(fn, index_pos) != 0 then
		close(fn)
		g_last_error = "failed to seek to overlay index"
		return 0
	end if
	sequence idx_buf = io:get_bytes(fn, index_size)
	if length(idx_buf) != index_size then
		close(fn)
		g_last_error = "truncated overlay index"
		return 0
	end if

	sequence cr = read_u32_from(idx_buf, 1)
	if cr[1] < 0 then
		close(fn)
		g_last_error = "corrupt overlay entry count"
		return 0
	end if
	atom count = cr[1]
	integer pos = cr[2]

	sequence entries = {}
	map:map lookup = map:new()

	for i = 1 to count do
		sequence ur = read_str_from(idx_buf, pos)
		if ur[1] = 0 then
			close(fn)
			g_last_error = "corrupt overlay url_path"
			return 0
		end if
		sequence url_path = ur[2]
		pos = ur[3]

		sequence orr = read_u64_from(idx_buf, pos)
		if orr[1] < 0 then
			close(fn)
			g_last_error = "corrupt overlay offset"
			return 0
		end if
		atom rel_off = orr[1]
		pos = orr[2]

		sequence szr = read_u64_from(idx_buf, pos)
		if szr[1] < 0 then
			close(fn)
			g_last_error = "corrupt overlay size"
			return 0
		end if
		atom sz = szr[1]
		pos = szr[2]

		sequence mr = read_str_from(idx_buf, pos)
		if mr[1] = 0 then
			close(fn)
			g_last_error = "corrupt overlay mime_type"
			return 0
		end if
		sequence mime = mr[2]
		pos = mr[3]

		sequence er = read_str_from(idx_buf, pos)
		if er[1] = 0 then
			close(fn)
			g_last_error = "corrupt overlay etag"
			return 0
		end if
		sequence etag = er[2]
		pos = er[3]

		if rel_off + sz > data_span then
			close(fn)
			g_last_error = "overlay entry exceeds data section bounds"
			return 0
		end if

		atom fz = 0
		if sz <= g_freeze_threshold then
			sequence raw = ""
			if sz > 0 then
				if io:seek(fn, overlay_start + rel_off) != 0 then
					close(fn)
					g_last_error = "failed to seek to overlay asset"
					return 0
				end if
				raw = io:get_bytes(fn, sz)
				if length(raw) != sz then
					close(fn)
					g_last_error = "truncated overlay asset data"
					return 0
				end if
			end if
			fz = shared_freeze(raw)
		end if

		entries = append(entries, {url_path, rel_off, sz, mime, etag, fz})
		map:put(lookup, url_path, i)
	end for

	close(fn)
	g_exe_path = target
	g_overlay_start = overlay_start
	g_entries = entries
	g_entry_index = lookup
	g_loaded = 1
	return 1
end function

--**
-- Return `1` if an `"ESP1"` overlay is currently loaded.
public function esp_overlay_is_loaded()
	return g_loaded
end function

--**
-- Return the number of assets registered in the loaded overlay.
public function esp_overlay_count()
	return length(g_entries)
end function

--**
-- Return a list of all asset URL paths stored in the loaded overlay.
public function esp_overlay_list()
	sequence urls = repeat("", length(g_entries))
	for i = 1 to length(g_entries) do
		urls[i] = g_entries[i][E_URL]
	end for
	return urls
end function

--**
-- Look up metadata for `url_path` in the loaded overlay.
-- Returns a `map` with `"url_path"`, `"size"`, `"mime_type"`, `"etag"`, `"frozen"`,
-- or `0` if not found.
public function esp_overlay_get_meta(sequence url_path)
	if not g_loaded or not map:has(g_entry_index, url_path) then
		return 0
	end if
	integer idx = map:get(g_entry_index, url_path, 0)
	if idx < 1 or idx > length(g_entries) then
		return 0
	end if
	sequence e = g_entries[idx]
	map:map info = map:new()
	map:put(info, "url_path", e[E_URL])
	map:put(info, "size", e[E_SIZE])
	map:put(info, "mime_type", e[E_MIME])
	map:put(info, "etag", e[E_ETAG])
	map:put(info, "frozen", e[E_FROZEN] != 0)
	return info
end function

--**
-- Retrieve an asset's metadata and raw bytes from the loaded overlay.
-- Returns a `map` with `"url_path"`, `"size"`, `"mime_type"`, `"etag"`, `"frozen"`,
-- and `"bytes"`, or `0` if not found or unreadable.
public function esp_overlay_read(sequence url_path)
	if not g_loaded or not map:has(g_entry_index, url_path) then
		return 0
	end if
	integer idx = map:get(g_entry_index, url_path, 0)
	if idx < 1 or idx > length(g_entries) then
		return 0
	end if
	sequence e = g_entries[idx]
	sequence bytes = ""

	if e[E_FROZEN] != 0 then
		bytes = frozen_get(e[E_FROZEN])
	elsif e[E_SIZE] > 0 then
		integer fn = open(g_exe_path, "rb")
		if fn = -1 then
			return 0
		end if
		if io:seek(fn, g_overlay_start + e[E_OFFSET]) != 0 then
			close(fn)
			return 0
		end if
		bytes = io:get_bytes(fn, e[E_SIZE])
		close(fn)
		if length(bytes) != e[E_SIZE] then
			return 0
		end if
	end if

	map:map info = map:new()
	map:put(info, "url_path", e[E_URL])
	map:put(info, "size", e[E_SIZE])
	map:put(info, "mime_type", e[E_MIME])
	map:put(info, "etag", e[E_ETAG])
	map:put(info, "frozen", e[E_FROZEN] != 0)
	map:put(info, "bytes", bytes)
	return info
end function
