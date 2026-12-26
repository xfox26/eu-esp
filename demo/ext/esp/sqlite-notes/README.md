# ESP + `eu-sqlite` Notes Demo

A minimal CRUD web app combining **`eu-esp`** (`.esp` server pages + HTTP/1.1 multi-thread server) and **`eu-sqlite`** (SQLite 3.55.0 with WAL mode and parameterized queries).

## Layout

- `pages/index.esp` — HTML view rendered directly with `.esp` tags (`<% ... %>`, `<%= ... %>`, `<%@ include %>`) and `ext/sqlite/sqlite.e`.
- `pages/partials/header.esp` / `pages/partials/footer.esp` — Shared layout partials.
- `server.ex` — Schema setup, action routes (`POST /notes`, `POST /notes/:id/delete`), and JSON API (`GET /api/notes`).
- `public/css/style.css` — Stylesheet served as a static asset.

## Features

- `GET /` — List and search notes (`?q=...`) via `pages/index.esp` with automatic XSS escaping.
- `POST /notes` — Create a note using parameterized SQL (`INSERT INTO notes ... VALUES (?, ?)`).
- `POST /notes/:id/delete` — Delete a note by ID using route parameters.
- `GET /api/notes` — JSON API endpoint returning all notes.
- Thread-safe by design: each handler/page opens a short-lived WAL connection so concurrent workers and `try_call()` never share mutable handles.

## Running

From a **Threaded Euphoria Bundle** installation (both `ext/esp` and `ext/sqlite` already installed):

```bash
cd demo/ext/esp/sqlite-notes
eui server.ex --port 8080
```

From local source clones (`EUINC` ensures `ESP_DEV` hot-reload subprocesses also find `ext/sqlite`):

```bash
EUINC="$(pwd)/include:/path/to/eu-sqlite/include" \
LD_LIBRARY_PATH="/path/to/eu-sqlite/lib" \
  eui demo/ext/esp/sqlite-notes/server.ex --port 8080 --db tmp/notes.db
```

## CLI Flags

- `--host <addr>` (default `127.0.0.1`)
- `--port <port>` (default `8080`)
- `--db <path>` (default `data/notes.db`)
