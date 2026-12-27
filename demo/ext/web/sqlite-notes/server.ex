-- eu-web + eu-sqlite Notes Demo (Zero-ifdef, .eup pages, SQLite WAL, parameterized SQL, XSS-safe)
--
-- HTML UI is rendered by .eup pages under pages/ (index.eup + partials/).
-- Action and JSON API routes are registered in server.ex.
--
-- In a Threaded Euphoria Bundle install:
--   cd demo/ext/web/sqlite-notes
--   eui server.ex --port 8080
--
-- From source clones (without Bundle):
--   EUINC=include:/path/to/eu-sqlite/include eui demo/ext/web/sqlite-notes/server.ex --port 8080

include std/map.e
include std/convert.e
include std/filesys.e
include std/text.e
include ext/web/server.e
include ext/sqlite/sqlite.e

sequence g_db_path = "data/notes.db"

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

procedure ensure_db_dir(sequence db_path)
	sequence parent = to_native_path(filesys:dirname(db_path))
	if length(parent) > 0 and not filesys:file_exists(parent) then
		filesys:create_directory(parent, 448, 1)
	end if
end procedure

function init_schema(sequence db_path)
	ensure_db_dir(db_path)
	atom db = db_open(db_path)
	if db = 0 then
		return 0
	end if
	integer rc = db_exec(db,
		"CREATE TABLE IF NOT EXISTS notes (" &
		"  id INTEGER PRIMARY KEY AUTOINCREMENT," &
		"  title TEXT NOT NULL," &
		"  body TEXT NOT NULL DEFAULT ''," &
		"  created_at TEXT NOT NULL DEFAULT (datetime('now'))" &
		")")
	db_close(db)
	return rc = EUSQL_OK
end function

function json_escape(sequence s)
	sequence out = "\""
	for i = 1 to length(s) do
		integer c = s[i]
		switch c do
			case '"' then out &= "\\\""
			case '\\' then out &= "\\\\"
			case '\n' then out &= "\\n"
			case '\r' then out &= "\\r"
			case '\t' then out &= "\\t"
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

-- ============================================================================
-- Helper used only by this demo so `eui server.ex` works from any directory.
-- In your own project you do NOT need this function — just set:
--   map:put(cfg, "pages_dir", "pages")
--   map:put(cfg, "static_dir", "public")
-- ============================================================================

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
	if filesys:file_exists("demo/ext/web/sqlite-notes/pages") then
		return "demo/ext/web/sqlite-notes/"
	end if
	return ""
end function

-- ============================================================================
-- Action & JSON API route handlers (each opens a short-lived WAL connection so
-- handlers are isolated and safe across concurrent worker threads / try_call).
-- ============================================================================

procedure handle_create_note()
	sequence title = text:trim(req_form("title", ""))
	sequence body = text:trim(req_form("body", ""))
	if length(title) = 0 then
		res_status(400)
		res_write("Title is required.")
		return
	end if

	atom db = db_open(g_db_path)
	if db = 0 then
		res_status(500)
		res_write("Failed to open SQLite database.")
		return
	end if
	integer rc = db_exec(db, "INSERT INTO notes (title, body) VALUES (?, ?)", {title, body})
	db_close(db)

	if rc != EUSQL_OK then
		res_status(500)
		res_write("Failed to save note.")
		return
	end if
	res_redirect("/", 303)
end procedure

procedure handle_delete_note()
	atom nid = floor(convert:to_number(req_param("id", "0")))
	if nid <= 0 then
		res_status(400)
		res_write("Invalid note id.")
		return
	end if

	atom db = db_open(g_db_path)
	if db = 0 then
		res_status(500)
		res_write("Failed to open SQLite database.")
		return
	end if
	db_exec(db, "DELETE FROM notes WHERE id = ?", {nid})
	db_close(db)

	res_redirect("/", 303)
end procedure

procedure handle_api_notes()
	atom db = db_open(g_db_path)
	if db = 0 then
		res_json("{\"error\":\"database unavailable\"}", 500)
		return
	end if
	object rows = db_query(db, "SELECT id, title, body, created_at FROM notes ORDER BY id DESC")
	db_close(db)
	if atom(rows) then
		res_json("{\"error\":\"query failed\"}", 500)
		return
	end if

	sequence out = "["
	for i = 1 to length(rows) do
		sequence r = rows[i]
		if i > 1 then
			out &= ","
		end if
		out &= sprintf("{\"id\":%d,\"title\":%s,\"body\":%s,\"created_at\":%s}", {
			r[1], json_escape(r[2]), json_escape(r[3]), json_escape(r[4])
		})
	end for
	out &= "]"
	res_json(out, 200)
end procedure

procedure main()
	sequence base = find_demo_dir()
	sequence host = "127.0.0.1"
	integer port = 8080

	sequence args = command_line()
	integer i = 3
	while i <= length(args) do
		sequence a = args[i]
		if equal(a, "--port") and i + 1 <= length(args) then
			port = floor(convert:to_number(args[i + 1]))
			i += 2
		elsif equal(a, "--host") and i + 1 <= length(args) then
			host = args[i + 1]
			i += 2
		elsif equal(a, "--db") and i + 1 <= length(args) then
			g_db_path = args[i + 1]
			i += 2
		else
			i += 1
		end if
	end while

	if not init_schema(g_db_path) then
		printf(2, "Failed to initialize SQLite database at %s: %s\n", {g_db_path, db_errmsg()})
		abort(1)
	end if

	-- Share the configured DB path with .eup pages via app state
	-- (available in both WEB_DEV subprocesses and WEB_PROD workers).
	app_set("db_path", g_db_path)

	map:map cfg = map:new()
	map:put(cfg, "host", host)
	map:put(cfg, "port", port)
	map:put(cfg, "pages_dir", base & "pages")
	map:put(cfg, "static_dir", base & "public")

	integer srv = web_create(cfg)
	web_route(srv, "POST", "/notes", routine_id("handle_create_note"))
	web_route(srv, "POST", "/notes/:id/delete", routine_id("handle_delete_note"))
	web_route(srv, "GET", "/api/notes", routine_id("handle_api_notes"))

	printf(1, "eu-web + SQLite Notes listening on http://%s:%d (db=%s)\n", {host, port, g_db_path})
	web_start(srv)
end procedure

main()
