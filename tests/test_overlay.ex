include std/unittest.e
include std/io.e
include std/filesys.e
include std/map.e

include ext/esp/overlay.e

sequence base = filesys:join_path({"tmp", "test_overlay"})
if not filesys:file_exists(filesys:join_path({base, "public", "css"})) then
	filesys:create_directory(filesys:join_path({base, "public", "css"}), 448, 1)
end if
if not filesys:file_exists(filesys:join_path({base, "public", "bin"})) then
	filesys:create_directory(filesys:join_path({base, "public", "bin"}), 448, 1)
end if

sequence css_data = "body { color: #333; background: #fff; }\n"
sequence bin_data = {}
for b = 0 to 255 do
	bin_data = append(bin_data, b)
end for
sequence big_data = repeat('A', 2048)

io:write_file(base & "/public/css/style.css", css_data, io:BINARY_MODE)
io:write_file(base & "/public/bin/bytes.dat", bin_data, io:BINARY_MODE)
io:write_file(base & "/public/big.txt", big_data, io:BINARY_MODE)
io:write_file(base & "/public/empty.txt", "", io:BINARY_MODE)

sequence stub_exe = base & "/stub_bin"
sequence stub_header = "FAKE-ELF-BINARY-CONTENT-1234567890"
io:write_file(stub_exe, stub_header, io:BINARY_MODE)

-- 1. Before packing
test_equal("stub has no overlay before pack", 0, esp_overlay_has(stub_exe))
test_equal("load returns 0 without overlay", 0, esp_overlay_load(stub_exe))

-- 2. MIME detection
test_equal("mime css", "text/css; charset=utf-8", esp_mime_type("/css/style.css"))
test_equal("mime js", "application/javascript; charset=utf-8", esp_mime_type("app.js"))
test_equal("mime png", "image/png", esp_mime_type("logo.PNG"))
test_equal("mime unknown", "application/octet-stream", esp_mime_type("file.xyz"))

-- 3. Pack overlay
test_equal("esp_overlay_pack succeeds", 1, esp_overlay_pack(stub_exe, base & "/public"))
test_equal("stub has overlay after pack", 1, esp_overlay_has(stub_exe))

-- Verify footer magic manually at EOF
sequence packed = io:read_file(stub_exe, io:BINARY_MODE)
test_equal("original stub prefix intact", stub_header, packed[1 .. length(stub_header)])
test_equal("last 16 bytes start with ESP1", "ESP1", packed[$ - 15 .. $ - 12])

-- 4. Load with freeze threshold = 512 (so css/bytes/empty are frozen, big.txt uses seek!)
esp_overlay_set_freeze_threshold(512)
test_equal("esp_overlay_load succeeds", 1, esp_overlay_load(stub_exe))
test_equal("overlay is loaded", 1, esp_overlay_is_loaded())
test_equal("overlay count", 4, esp_overlay_count())

map:map css = esp_overlay_read("/css/style.css")
test_true("css found", not equal(css, 0))
test_equal("css bytes exact", css_data, map:get(css, "bytes", ""))
test_equal("css mime", "text/css; charset=utf-8", map:get(css, "mime_type", ""))
test_equal("css frozen", 1, map:get(css, "frozen", 0))
test_equal("css etag matches computed", esp_compute_etag(css_data), map:get(css, "etag", ""))

map:map bin = esp_overlay_read("/bin/bytes.dat")
test_equal("binary 0..255 exact", bin_data, map:get(bin, "bytes", {}))
test_equal("binary frozen", 1, map:get(bin, "frozen", 0))

map:map big = esp_overlay_read("/big.txt")
test_equal("big file bytes exact via seek", big_data, map:get(big, "bytes", ""))
test_equal("big file NOT frozen (uses seek)", 0, map:get(big, "frozen", 1))

map:map emp = esp_overlay_read("/empty.txt")
test_equal("empty file bytes", "", map:get(emp, "bytes", "x"))
test_equal("empty file size", 0, map:get(emp, "size", -1))

test_equal("missing asset returns 0", 0, esp_overlay_read("/no-such-file.txt"))
test_equal("missing meta returns 0", 0, esp_overlay_get_meta("/no-such-file.txt"))

esp_overlay_unload()
test_equal("overlay unloaded", 0, esp_overlay_is_loaded())

-- 5. Corrupt footer handling
sequence corrupt = base & "/corrupt_bin"
io:write_file(corrupt, "DATA" & "ESP1" & repeat(255, 8) & repeat(1, 4), io:BINARY_MODE)
test_equal("corrupt overlay rejected by has", 0, esp_overlay_has(corrupt))
test_equal("corrupt overlay rejected by load", 0, esp_overlay_load(corrupt))

-- 6. Empty public/ directory packing
sequence empty_pub = base & "/empty_pub"
if not filesys:file_exists(empty_pub) then
	filesys:create_directory(empty_pub, 448, 1)
end if
sequence empty_exe = base & "/empty_pub_bin"
io:write_file(empty_exe, "STUB", io:BINARY_MODE)
test_equal("pack empty public dir succeeds", 1, esp_overlay_pack(empty_exe, empty_pub))
test_equal("load empty public overlay succeeds", 1, esp_overlay_load(empty_exe))
test_equal("empty overlay count is 0", 0, esp_overlay_count())
esp_overlay_unload()

test_report()
