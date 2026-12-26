include std/map.e
include std/convert.e
include std/error.e
include std/filesys.e
include ext/esp/server.e

procedure demo_header_mw()
	res_header("X-Powered-By", "ESP/1.0")
end procedure

procedure demo_crash_route()
	res_write("partial-body-should-never-be-sent")
	crash("Intentional crash test on /crash")
end procedure

-- Helper used only by this demo so `eui server.ex` works from any working directory
-- (inside simple-server/, from another folder, or from the repository root).
-- In your own project you do NOT need this function — just set:
--   map:put(cfg, "pages_dir", "pages")
--   map:put(cfg, "static_dir", "public")
function find_demo_dir()
	if filesys:file_exists("pages") then
		return ""
	end if
	sequence args = command_line()
	if length(args) >= 2 then
		sequence script_dir = filesys:dirname(args[2])
		if length(script_dir) > 0 and filesys:file_exists(script_dir & "/pages") then
			return script_dir & "/"
		end if
	end if
	if filesys:file_exists("demo/ext/esp/simple-server/pages") then
		return "demo/ext/esp/simple-server/"
	end if
	return ""
end function

procedure main()
	sequence base = find_demo_dir()
	map:map cfg = map:new()
	map:put(cfg, "host", "127.0.0.1")
	map:put(cfg, "port", 8080)
	map:put(cfg, "pages_dir", base & "pages")
	map:put(cfg, "static_dir", base & "public")
	map:put(cfg, "upload_tmp_dir", "./tmp/uploads")

	sequence args = command_line()
	integer i = 3
	while i <= length(args) do
		sequence a = args[i]
		if equal(a, "--port") and i + 1 <= length(args) then
			map:put(cfg, "port", floor(convert:to_number(args[i + 1])))
			i += 2
		elsif equal(a, "--host") and i + 1 <= length(args) then
			map:put(cfg, "host", args[i + 1])
			i += 2
		elsif equal(a, "--workers") and i + 1 <= length(args) then
			map:put(cfg, "workers", floor(convert:to_number(args[i + 1])))
			i += 2
		else
			i += 1
		end if
	end while

	-- Mode is automatic: ESP_DEV under `eui`, ESP_PROD when bundled with tools/esp_build.ex
	integer srv = esp_create(cfg)
	esp_use(srv, routine_id("demo_header_mw"))
	esp_route(srv, "GET", "/crash", routine_id("demo_crash_route"))

	printf(1, "ESP demo listening on http://%s:%d\n", {
		map:get(cfg, "host", "127.0.0.1"),
		map:get(cfg, "port", 8080)
	})
	esp_start(srv)
end procedure

main()
