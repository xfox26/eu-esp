include std/map.e
include std/convert.e
include std/error.e
include std/text.e
include esp/server.e

ifdef ESP_PROD_BUNDLE then
	include routes_gen.e
end ifdef

procedure parse_cli_opts(map:map cfg)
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
		elsif equal(a, "--mode") and i + 1 <= length(args) then
			sequence m = text:lower(args[i + 1])
			if equal(m, "prod") then
				map:put(cfg, "mode", ESP_PROD)
			else
				map:put(cfg, "mode", ESP_DEV)
			end if
			i += 2
		else
			i += 1
		end if
	end while
end procedure

procedure demo_logger_mw()
	res_header("X-Powered-By", "ESP/1.0")
end procedure

procedure demo_crash_route()
	res_write("partial-body-should-never-be-sent")
	crash("Intentional crash test on /crash")
end procedure

procedure main()
	map:map cfg = map:new()
	map:put(cfg, "host", "127.0.0.1")
	map:put(cfg, "port", 8080)
	map:put(cfg, "workers", 0)
	map:put(cfg, "max_upload_bytes", 10485760)
	map:put(cfg, "upload_tmp_dir", "./tmp/uploads")

	ifdef ESP_PROD_BUNDLE then
		map:put(cfg, "mode", ESP_PROD)
	elsedef
		map:put(cfg, "mode", ESP_DEV)
		map:put(cfg, "pages_dir", "demo/pages")
		map:put(cfg, "static_dir", "demo/public")
		map:put(cfg, "cache_dir", ".esp_cache")
	end ifdef

	parse_cli_opts(cfg)

	integer srv = esp_create(cfg)
	esp_use(srv, routine_id("demo_logger_mw"))

	ifdef ESP_PROD_BUNDLE then
		esp_register_embedded_pages(srv)
		esp_route(srv, "GET", "/crash", routine_id("esp_page_crash_test"))
	elsedef
		esp_route(srv, "GET", "/crash", routine_id("demo_crash_route"))
	end ifdef

	printf(1, "ESP demo listening on http://%s:%d (mode=%s)\n", {
		map:get(cfg, "host", "127.0.0.1"),
		map:get(cfg, "port", 8080),
		iif(map:get(cfg, "mode", ESP_DEV) = ESP_PROD, "ESP_PROD", "ESP_DEV")
	})
	esp_start(srv)
end procedure

function iif(integer cond, object a, object b)
	if cond then
		return a
	end if
	return b
end function

main()
