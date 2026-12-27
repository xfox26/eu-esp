-- eu-web + mDNS/DNS-SD Discovery Demo
--
-- Shows ext/web/server.e and ext/web/mdns.e working together while staying
-- 100% decoupled at library level.
--
-- Run with the Threaded Euphoria build that provides std/net/socket.e:
--   /path/to/eui -i /path/to/include -i include demo/ext/web/mdns-discovery/server.ex --name euphoria-web --port 8080

include std/map.e
include std/convert.e
include std/filesys.e
include std/text.e
include ext/web/server.e
include ext/web/mdns.e

integer g_mdns_handle = 0
integer g_port = 8080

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
	if filesys:file_exists("demo/ext/web/mdns-discovery/pages") then
		return "demo/ext/web/mdns-discovery/"
	end if
	return ""
end function

procedure handle_announce()
	if g_mdns_handle > 0 then
		mdns_announce(g_mdns_handle)
	end if
	res_redirect("/?announced=1", 303)
end procedure

procedure handle_api_info()
	sequence hn = mdns_get_hostname(g_mdns_handle)
	sequence ip = mdns_get_ip(g_mdns_handle)
	integer running = mdns_is_running(g_mdns_handle)
	sequence json = sprintf(
		"{\"hostname\":\"%s\",\"ip\":\"%s\",\"port\":%d,\"url\":\"http://%s:%d\",\"running\":%d}",
		{hn, ip, g_port, hn, g_port, running}
	)
	res_json(json, 200)
end procedure

procedure handle_api_resolve()
	sequence target = text:trim(req_query("host", ""))
	if length(target) = 0 then
		res_json("{\"error\":\"missing host query param\"}", 400)
		return
	end if
	sequence ip = mdns_resolve(target, 1500)
	sequence json = sprintf("{\"host\":\"%s\",\"ip\":\"%s\"}", {target, ip})
	res_json(json, 200)
end procedure

procedure main()
	sequence base = find_demo_dir()
	sequence host = "0.0.0.0"
	sequence mdns_name = "euphoria-web"
	sequence mdns_ip = ""
	integer debug_mdns = 1

	sequence args = command_line()
	integer i = 3
	while i <= length(args) do
		sequence a = args[i]
		if equal(a, "--port") and i + 1 <= length(args) then
			g_port = floor(convert:to_number(args[i + 1]))
			i += 2
		elsif equal(a, "--host") and i + 1 <= length(args) then
			host = args[i + 1]
			i += 2
		elsif equal(a, "--name") and i + 1 <= length(args) then
			mdns_name = args[i + 1]
			i += 2
		elsif equal(a, "--ip") and i + 1 <= length(args) then
			mdns_ip = args[i + 1]
			i += 2
		elsif equal(a, "--quiet") then
			debug_mdns = 0
			i += 1
		else
			i += 1
		end if
	end while

	mdns_set_debug(debug_mdns)
	g_mdns_handle = mdns_start(mdns_name, mdns_ip)
	if g_mdns_handle = 0 then
		printf(2, "Failed to start mDNS responder: %s\n", {mdns_last_error()})
		abort(1)
	end if

	mdns_add_service(g_mdns_handle, "_http._tcp", g_port, {"path=/", "app=web-mdns-demo"})

	sequence fqdn = mdns_get_hostname(g_mdns_handle)
	sequence detected_ip = mdns_get_ip(g_mdns_handle)

	-- Share mDNS metadata with .eup pages via app state
	app_set("mdns_hostname", fqdn)
	app_set("mdns_ip", detected_ip)
	app_set("mdns_port", g_port)

	map:map cfg = map:new()
	map:put(cfg, "host", host)
	map:put(cfg, "port", g_port)
	map:put(cfg, "pages_dir", base & "pages")
	map:put(cfg, "static_dir", base & "public")

	integer srv = web_create(cfg)
	web_route(srv, "POST", "/announce", routine_id("handle_announce"))
	web_route(srv, "GET", "/api/info", routine_id("handle_api_info"))
	web_route(srv, "GET", "/api/resolve", routine_id("handle_api_resolve"))

	printf(1, "eu-web + mDNS Discovery listening on http://%s:%d\n", {detected_ip, g_port})
	printf(1, "mDNS advertising http://%s:%d (_http._tcp)\n", {fqdn, g_port})

	web_start(srv)
	mdns_stop(g_mdns_handle)
end procedure

main()
