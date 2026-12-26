# ESP + `eu-sqlite` Notes Demo

A minimal CRUD web app combining **`eu-esp`** (HTTP/1.1 multi-thread server) and **`eu-sqlite`** (SQLite 3.55.0 with WAL mode and parameterized queries).

## Features

- `GET /` — List and search notes (`?q=...`) with automatic XSS escaping.
- `POST /notes` — Create a note using parameterized SQL (`INSERT INTO notes ... VALUES (?, ?)`).
- `POST /notes/:id/delete` — Delete a note by ID using route parameters.
- `GET /api/notes` — JSON API endpoint returning all notes.
- Thread-safe by design: each handler opens a short-lived WAL connection so concurrent workers and `try_call()` never share mutable handles.

## Running

From a **Threaded Euphoria Bundle** installation (both `ext/esp` and `ext/sqlite` already installed):

```bash
cd demo/ext/esp/sqlite_notes
eui server.ex --port 8080
```

From local source clones:

```bash
eui -i include -i /path/to/eu-sqlite/include demo/ext/esp/sqlite_notes/server.ex --port 8080 --db tmp/notes.db
```

## CLI Flags

- `--host <addr>` (default `127.0.0.1`)
- `--port <port>` (default `8080`)
- `--db <path>` (default `data/notes.db`)
