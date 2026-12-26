include std/unittest.e
include std/map.e
include std/io.e
include std/filesys.e

include ext/esp/http.e
include ext/esp/multipart.e

sequence tmp_dir = filesys:join_path({"tmp", "test_multipart_uploads"})
if not filesys:file_exists(tmp_dir) then
	filesys:create_directory(tmp_dir, 448, 1)
end if

-- 1. Boundary extraction
test_equal("boundary unquoted", "----ESP123",
	esp_extract_boundary("multipart/form-data; boundary=----ESP123"))
test_equal("boundary quoted", "abc=123",
	esp_extract_boundary("MULTIPART/FORM-DATA; charset=utf-8; BOUNDARY=\"abc=123\""))
test_equal("boundary missing", "",
	esp_extract_boundary("application/x-www-form-urlencoded"))
test_equal("boundary empty", "",
	esp_extract_boundary("multipart/form-data; boundary="))

-- 2. Mixed text fields + binary file + multiple files + traversal filename
sequence b = "ESPBOUNDARY99"
sequence bin_payload = {0, 1, 2, 13, 10, 45, 45, 127, 128, 254, 255}
sequence body =
	"--" & b & "\r\n" &
	"Content-Disposition: form-data; name=\"title\"\r\n\r\n" &
	"Relatório Final\r\n" &
	"--" & b & "\r\n" &
	"Content-Disposition: form-data; name=\"single\"; filename=\"../../etc/passwd\"\r\n" &
	"Content-Type: application/octet-stream\r\n\r\n" &
	bin_payload & "\r\n" &
	"--" & b & "\r\n" &
	"Content-Disposition: form-data; name=\"files\"; filename=\"a.txt\"\r\n" &
	"Content-Type: text/plain\r\n\r\n" &
	"alpha\r\n" &
	"--" & b & "\r\n" &
	"Content-Disposition: form-data; name=\"files\"; filename=\"b.txt\"\r\n" &
	"Content-Type: text/plain\r\n\r\n" &
	"beta\r\n" &
	"--" & b & "\r\n" &
	"Content-Disposition: form-data; name=\"empty_select\"; filename=\"\"\r\n" &
	"Content-Type: application/octet-stream\r\n\r\n" &
	"\r\n" &
	"--" & b & "--\r\n"

sequence ctype = "multipart/form-data; boundary=" & b
map:map res = esp_parse_multipart(ctype, body, 1024, tmp_dir)
test_equal("multipart parse ok", 1, map:get(res, "ok", 0))

map:map form = map:get(res, "form", 0)
map:map files = map:get(res, "files", 0)
test_equal("text field title", "Relatório Final", map:get(form, "title", ""))
test_equal("empty filename skipped", 0, map:has(files, "empty_select"))

sequence single_list = map:get(files, "single", {})
test_equal("single file count", 1, length(single_list))
map:map single_info = single_list[1]
test_equal("traversal sanitized", "passwd", map:get(single_info, "filename", ""))
test_equal("single file size", length(bin_payload), map:get(single_info, "size", -1))
test_equal("single file content-type", "application/octet-stream", map:get(single_info, "content_type", ""))
sequence single_tmp = map:get(single_info, "tmp_path", "")
test_equal("single tmp exists", 1, filesys:file_exists(single_tmp))
test_equal("single binary bytes exact", bin_payload, io:read_file(single_tmp, io:BINARY_MODE))

sequence multi_list = map:get(files, "files", {})
test_equal("multiple files count", 2, length(multi_list))
test_equal("multi file 1 content", "alpha", io:read_file(map:get(multi_list[1], "tmp_path", ""), io:BINARY_MODE))
test_equal("multi file 2 content", "beta", io:read_file(map:get(multi_list[2], "tmp_path", ""), io:BINARY_MODE))

-- Save one file via esp/http.e context and ensure cleanup removes only unsaved files
esp_ctx_reset()
esp_ctx_set_uploads(files)
sequence saved_dest = tmp_dir & "/saved_alpha.txt"
test_equal("req_file_save multi[1]", 1, req_file_save(multi_list[1], saved_dest))
esp_ctx_cleanup_uploads()
test_equal("saved file preserved", 1, filesys:file_exists(saved_dest))
test_equal("unsaved single removed", 0, filesys:file_exists(single_tmp))
test_equal("unsaved multi[2] removed", 0, filesys:file_exists(map:get(multi_list[2], "tmp_path", "")))
filesys:delete_file(saved_dest)

-- 3. Rejection above max_upload_bytes (exact limit accepted, +1 rejected with zero orphans)
sequence b2 = "LIMITBOUND"
sequence body_lim =
	"--" & b2 & "\r\n" &
	"Content-Disposition: form-data; name=\"f1\"; filename=\"ok.bin\"\r\n\r\n" &
	"12345\r\n" &
	"--" & b2 & "\r\n" &
	"Content-Disposition: form-data; name=\"f2\"; filename=\"too_big.bin\"\r\n\r\n" &
	"123456\r\n" &
	"--" & b2 & "--\r\n"

map:map res_over = esp_parse_multipart("multipart/form-data; boundary=" & b2, body_lim, 10, tmp_dir)
test_equal("over total max_upload_bytes rejected", 0, map:get(res_over, "ok", 1))
test_true("error mentions max_upload_bytes", match("max_upload_bytes", map:get(res_over, "error", "")) > 0)
test_equal("no leftover tmp paths returned", 0, length(map:get(res_over, "tmp_paths", {1})))

-- Check no stray files in tmp_dir
object leftover = filesys:dir(tmp_dir)
integer file_count = 0
if sequence(leftover) then
	for i = 1 to length(leftover) do
		sequence nm = leftover[i][filesys:D_NAME]
		if not equal(nm, ".") and not equal(nm, "..") then
			file_count += 1
		end if
	end for
end if
test_equal("zero orphan files on limit overflow", 0, file_count)

-- Exact boundary size accepted
sequence body_exact =
	"--" & b2 & "\r\n" &
	"Content-Disposition: form-data; name=\"f1\"; filename=\"exact.bin\"\r\n\r\n" &
	"1234567890\r\n" &
	"--" & b2 & "--\r\n"
map:map res_exact = esp_parse_multipart("multipart/form-data; boundary=" & b2, body_exact, 10, tmp_dir)
test_equal("exact max_upload_bytes accepted", 1, map:get(res_exact, "ok", 0))
esp_multipart_cleanup_paths(map:get(res_exact, "tmp_paths", {}))

-- 4. Unterminated multipart body
sequence body_bad = "--" & b2 & "\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nhello"
map:map res_bad = esp_parse_multipart("multipart/form-data; boundary=" & b2, body_bad, 100, tmp_dir)
test_equal("unterminated body rejected", 0, map:get(res_bad, "ok", 1))

test_report()
