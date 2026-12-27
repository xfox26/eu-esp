# eu-web + mDNS / DNS-SD Discovery Demo

Combines **`ext/web/server.e`** and the standalone **`ext/web/mdns.e`** module (RFC 6762 / RFC 6763 on `std/net/socket.e`) to advertise a `.local` hostname and `_http._tcp` service on the local network — while keeping both modules 100% decoupled at library level.

## Layout

- `server.ex` — Starts the mDNS responder thread, registers the `_http._tcp` DNS-SD service, shares mDNS metadata via `app_set()`, mounts eu-web routes, and calls `mdns_stop()` on shutdown.
- `pages/index.eup` — `.eup` page showing the `.local` hostname, auto-detected LAN IPv4, service port, **Force mDNS Announce** button, and interactive **Resolve `.local` Hostname** form (imports `ext/web/mdns.e` directly inside `<% ... %>`).
- `pages/partials/header.eup` / `pages/partials/footer.eup` — Shared layout partials.
- `public/css/style.css` — Stylesheet served as a static asset.

## How It Works

1. `server.ex` calls `mdns_set_debug(1)` (unless `--quiet` is passed) so every mDNS event is printed in real time to `stdout` with immediate flush.
2. `mdns_start(name, ip)` spawns a dedicated OS thread (`std/thread.e`) that binds UDP `0.0.0.0:5353`, joins multicast group `224.0.0.251` via `std/net/socket.e`, auto-detects the primary LAN IPv4 (via `connect("8.8.8.8", 53)` + `local_address()`), and sends an initial unsolicited announcement.
3. `mdns_add_service(handle, "_http._tcp", port, {"path=/", "app=web-mdns-demo"})` registers the DNS-SD service (`PTR`, `SRV`, `TXT`, and `_services._dns-sd._udp.local` meta-query support) and triggers an immediate announcement.
4. Incoming multicast queries matching `<name>.local` or `_http._tcp.local` are answered by the responder thread; legacy unicast queries (source port != `5353` or `QU` bit) reply directly to the sender.
5. On graceful shutdown, `mdns_stop(handle)` sends a goodbye packet (`TTL = 0`), leaves the multicast group, closes the UDP socket, and joins the responder thread.

## `ext/web/mdns.e` Functions Used

| Function | Where Used | Purpose |
| :--- | :--- | :--- |
| `mdns_set_debug(enabled)` | `server.ex` | Enables/disables `[mDNS]` stdout debug logging |
| `mdns_start(hostname, ip)` | `server.ex` | Starts the responder thread for `<hostname>.local` |
| `mdns_add_service(h, type, port, txt)` | `server.ex` | Registers `_http._tcp` with TXT records |
| `mdns_get_hostname(h)` | `server.ex`, `/api/info` | Returns normalized `<hostname>.local` |
| `mdns_get_ip(h)` | `server.ex`, `/api/info` | Returns announced/detected IPv4 address |
| `mdns_is_running(h)` | `/api/info` | Reports `1` if the responder thread is active |
| `mdns_announce(h)` | `POST /announce` | Forces an immediate unsolicited multicast announcement |
| `mdns_resolve(hostname, timeout_ms)` | `pages/index.eup`, `/api/resolve` | Resolves a `.local` hostname via UDP `224.0.0.251:5353` |
| `mdns_last_error()` | `server.ex`, `pages/index.eup` | Reports the last error string on failure |
| `mdns_stop(h)` | `server.ex` | Sends goodbye (`TTL = 0`) and shuts down cleanly |

## Routes

- `GET /` — Status page (`pages/index.eup`), also accepts `?resolve=<host.local>` and `?announced=1`.
- `POST /announce` — Triggers `mdns_announce()` and redirects to `/?announced=1` (`303`).
- `GET /api/info` — JSON `{hostname, ip, port, url, running}`.
- `GET /api/resolve?host=<name>` — JSON `{host, ip}` (resolves via `mdns_resolve()` with `1500 ms` timeout).

## Running

Requires a `threaded_euphoria` build providing `std/net/socket.e` (e.g. `v4.2.0-threaded.9+` local build). When running from source clones, set `EUINC` so `WEB_DEV` subprocesses also find `std/net/socket.e` and `ext/web/mdns.e`:

```bash
EUINC="$(pwd)/include:/home/doug/threadEU/include" \
  /home/doug/threadEU/source/build-linux-x64/eui \
  demo/ext/web/mdns-discovery/server.ex --name euphoria-web --port 8080
```

### Sample Debug Output

```text
[mDNS] announce (initial) -> 224.0.0.251:5353 euphoria-web.local (ttl=120, services=0, 46 bytes)
[mDNS] started responder for euphoria-web.local -> 192.168.1.42 (ttl=120, handle=1)
[mDNS] add_service _http._tcp.local (instance=euphoria-web._http._tcp.local, port=8080, txt_count=2)
[mDNS] announce -> 224.0.0.251:5353 euphoria-web.local (ttl=120, services=1, 296 bytes)
[mDNS] query match from 192.168.1.42:37663 -> [euphoria-web.local A (QU)]
[mDNS] reply (unicast) -> 192.168.1.42:37663 (46 bytes)
```

For the full list of `[mDNS]` log messages and their meanings, see [`docs/ext/web/ARCHITECTURE.md`](../../../docs/ext/web/ARCHITECTURE.md#mdns-debug-log-messages-reference).

### Testing from Another Device on the LAN

```bash
ping euphoria-web.local
avahi-resolve -n euphoria-web.local
dns-sd -B _http._tcp local.
```

> **Note:** On WSL2, multicast traffic (`224.0.0.251:5353`) is usually scoped to the WSL virtual network. To test discovery from a phone or another PC on your LAN, run directly on native Linux or Windows.

## CLI Flags

- `--name <hostname>` (default `euphoria-web` → `euphoria-web.local`)
- `--ip <ipv4>` (optional; empty auto-detects the primary LAN interface)
- `--host <addr>` (default `0.0.0.0`)
- `--port <port>` (default `8080`)
- `--quiet` (disable `[mDNS]` stdout debug logging, enabled by default)
