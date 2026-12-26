-- ESP + eu-sqlite Notes Demo (Zero-ifdef, SQLite WAL, parameterized SQL, XSS-safe)
--
-- In a Threaded Euphoria Bundle install:
--   cd demo/ext/esp/sqlite-notes
--   eui server.ex --port 8080
--
-- From source clones (without Bundle):
--   eui -i include -i /path/to/eu-sqlite/include demo/ext/esp/sqlite-notes/server.ex --port 8080

include std/map.e
include std/convert.e
include std/filesys.e
include std/text.e
include ext/esp/server.e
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
-- Route handlers (each opens a short-lived WAL connection so handlers are
-- 100% isolated and safe across concurrent ESP worker threads / try_call).
-- ============================================================================

procedure handle_index()
	sequence q = text:trim(req_query("q", ""))
	atom db = db_open(g_db_path)
	if db = 0 then
		res_status(500)
		res_write("Failed to open SQLite database: " & html_escape(db_errmsg()))
		return
	end if

	object rows = {}
	if length(q) > 0 then
		sequence pattern = "%" & q & "%"
		rows = db_query(db,
			"SELECT id, title, body, created_at FROM notes " &
			"WHERE title LIKE ? OR body LIKE ? ORDER BY id DESC",
			{pattern, pattern})
	else
		rows = db_query(db,
			"SELECT id, title, body, created_at FROM notes ORDER BY id DESC")
	end if
	db_close(db)

	if atom(rows) then
		res_status(500)
		res_write("SQLite query failed.")
		return
	end if

	res_write("<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\">")
	res_write("<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">")
	res_write("<title>ESP + eu-sqlite Notes</title>")
	res_write("<link rel=\"stylesheet\" href=\"/css/style.css\"></head><body>")
	res_write("<header class=\"site-header\"><div class=\"container\">")
	res_write("<a class=\"brand\" href=\"/\">ESP + SQLite Notes</a>")
	res_write("<nav><a href=\"/\">Notes</a><a href=\"/api/notes\">JSON API</a></nav>")
	res_write("</div></header><main class=\"container\">")

	res_write("<section class=\"card\">")
	res_write("<h1>New Note</h1>")
	res_write("<form class=\"note-form\" method=\"post\" action=\"/notes\">")
	res_write("<input type=\"text\" name=\"title\" placeholder=\"Title\" required maxlength=\"120\">")
	res_write("<textarea name=\"body\" rows=\"3\" placeholder=\"Write a note...\"></textarea>")
	res_write("<button class=\"btn\" type=\"submit\">Save Note</button>")
	res_write("</form></section>")

	res_write("<section class=\"card\">")
	res_write("<div class=\"list-header\">")
	res_write(sprintf("<h2>Saved Notes (%d)</h2>", length(rows)))
	res_write("<form class=\"search-form\" method=\"get\" action=\"/\">")
	res_write("<input type=\"text\" name=\"q\" placeholder=\"Search...\" value=\"")
	res_write_escaped(q)
	res_write("\"><button class=\"btn btn-secondary\" type=\"submit\">Search</button>")
	if length(q) > 0 then
		res_write(" <a class=\"btn btn-secondary\" href=\"/\">Clear</a>")
	end if
	res_write("</form></div>")

	if length(rows) = 0 then
		res_write("<p class=\"muted\">No notes found.</p>")
	else
		for i = 1 to length(rows) do
			sequence r = rows[i]
			atom nid = r[1]
			sequence title = r[2]
			sequence body = r[3]
			sequence created_at = r[4]

			res_write("<article class=\"note\">")
			res_write("<div class=\"note-head\"><h3>")
			res_write_escaped(title)
			res_write("</h3><span class=\"muted\">")
			res_write_escaped(created_at)
			res_write("</span></div>")
			if length(body) > 0 then
				res_write("<p>")
				res_write_escaped(body)
				res_write("</p>")
			end if
			res_write(sprintf("<form method=\"post\" action=\"/notes/%d/delete\">", nid))
			res_write("<button class=\"btn btn-danger btn-sm\" type=\"submit\">Delete</button>")
			res_write("</form></article>")
		end for
	end if

	res_write("</section></main>")
	res_write("<footer class=\"site-footer\"><div class=\"container\">")
	res_write("Powered by eu-esp + eu-sqlite (SQLite ")
	res_write_escaped(db_version())
	res_write(")</div></footer></body></html>")
end procedure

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
	sequence host = "127.0.0.1"
	integer port = 8080
	sequence static_dir = "public"

	sequence args = command_line()
	if not filesys:file_exists(static_dir) and length(args) >= 2 then
		sequence script_dir = filesys:dirname(args[2])
		if length(script_dir) > 0 and filesys:file_exists(script_dir & "/public") then
			static_dir = script_dir & "/public"
		elsif filesys:file_exists("demo/ext/esp/sqlite-notes/public") then
			static_dir = "demo/ext/esp/sqlite-notes/public"
		end if
	end if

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

	map:map cfg = map:new()
	map:put(cfg, "host", host)
	map:put(cfg, "port", port)
	map:put(cfg, "static_dir", static_dir)

	integer srv = esp_create(cfg)
	esp_route(srv, "GET", "/", routine_id("handle_index"))
	esp_route(srv, "POST", "/notes", routine_id("handle_create_note"))
	esp_route(srv, "POST", "/notes/:id/delete", routine_id("handle_delete_note"))
	esp_route(srv, "GET", "/api/notes", routine_id("handle_api_notes"))

	printf(1, "ESP + SQLite Notes listening on http://%s:%d (db=%s)\n", {host, port, g_db_path})
	esp_start(srv)
end procedure

main()
