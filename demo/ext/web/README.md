# `eu-web` Demos

Runnable example applications showcasing **eu-web (Euphoria Web Pages)**:

| Demo | Description | Dependencies |
| :--- | :--- | :--- |
| [`simple-server/`](./simple-server/server.ex) | Classic `.eup` templates, partials, automatic XSS escaping, `multipart/form-data` uploads, sessions, atomic `app_inc` counter, static `ETag`/`304`, crash isolation, and single-executable `"WEB1"` bundling. | `threaded_euphoria` stdlib only |
| [`sqlite-notes/`](./sqlite-notes/README.md) | Notes CRUD web app + JSON API using WAL mode, parameterized SQL queries, route `:id` params, and XSS-safe HTML rendering. | `eu-web` + `eu-sqlite` |
| [`mdns-discovery/`](./mdns-discovery/README.md) | Advertises a `.local` hostname and `_http._tcp` DNS-SD service on a dedicated thread, with live announce and `.local` resolver UI. | `eu-web` + `std/net/socket.e` (`v4.2.0-threaded.9+`) |

## Quick Start

```bash
# Simple server (WEB_DEV hot-reload)
eui demo/ext/web/simple-server/server.ex --port 8080

# Build simple-server as a single portable executable
eui tools/web_build.ex demo/ext/web/simple-server -o tmp/demo_web
```

See [`sqlite-notes/README.md`](./sqlite-notes/README.md) for instructions on running the SQLite Notes demo.
