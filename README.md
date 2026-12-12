# odin-http

A small, dependency-free HTTP/1.1 server library for Odin (`package http`), plus a runnable example app.
It implements wire syntax, framing and connection handling (RFC 9110, 9112, 9931) and **nothing above that**:
no routing, middleware, templates, cookies/sessions or JSON. Build those in a framework that imports this package.

- Only `base:` and `core:` are used.
- Bounded worker-thread pool (no thread per connection); blocking handlers (database drivers etc.) are fine.
- Per-request arena, reset after every request, so memory stays flat on keep-alive connections.
- Hardened parser: request-smuggling defenses, size limits, timeouts, graceful shutdown.

Tested with Odin `dev-2026-12`.

> **Status:** not production-hardened. Read [Operational boundaries](#operational-boundaries) before deploying.

## Use it from another repository

```sh
git submodule add <url-of-this-repo> third_party/odin-http
odin build . -collection:lib=third_party/odin-http
```

```odin
import "lib:http"
```

For the language server, add the same collection to your `ols.json`:
`"collections": [{ "name": "lib", "path": "third_party/odin-http" }]`.

This repo's own `example_app` imports the library the same way (`-collection:lib=.`).

### Vendored installation (release archives)

Each `v*` tag publishes `odin-http-<tag>.tar.gz`, `.zip` and `SHA256SUMS.txt` on the Releases page. Both archives unpack to a single `odin-http/` directory (sources, `LICENSE`, `README.md`, `SECURITY.md`):

```sh
sha256sum -c --ignore-missing SHA256SUMS.txt
mkdir -p vendor && tar xzf odin-http-<tag>.tar.gz -C vendor   # or: unzip odin-http-<tag>.zip -d vendor
odin build . -collection:vendor=vendor
```

```odin
import http "vendor:odin-http"
```

## Minimal server

```odin
handle :: proc(ctx: rawptr, req: ^http.Request, res: ^http.Response) {
	http.response_write_string(res, "hello\n")
}

main :: proc() {
	s := http.Server{address = ":8080", handler = http.Handler{handle = handle}} // unset fields get safe defaults
	if err := http.server_listen(&s); err != nil {return}
	// ... wait for a signal ...
	http.shutdown(&s, 5 * time.Second)
}
```

## Handlers and building a router on top

Odin procedures cannot capture state, so a handler is a proc plus a context pointer:

```odin
Handler_Proc :: #type proc(ctx: rawptr, req: ^Request, res: ^Response)
Handler :: struct { handle: Handler_Proc, ctx: rawptr }
```

A Gin-style engine owns its routes and middleware, and passes itself through `ctx`:

```odin
Engine :: struct { routes: [dynamic]Route, middleware: [dynamic]Middleware }

engine_dispatch :: proc(ctx: rawptr, req: ^http.Request, res: ^http.Response) {
	e := cast(^Engine)ctx
	// match req.method / req.path against e.routes, run middleware, call the route handler
}

server := http.Server{address = ":8080", handler = http.Handler{handle = engine_dispatch, ctx = &engine}}
```

See `example_app/main.odin` for a hand-written dispatcher using `App_Context`.

## API summary

**Request** (`req`): `method` (enum, `.Custom` for other tokens), `method_raw`, `version`, `proto_major`/`proto_minor`,
`raw_target` (as received), `target_form` (origin/absolute/authority/asterisk), `raw_path`, `path` (percent-decoded,
not dot-segment normalised), `raw_query`, `host` (absolute-form authority wins over `Host`, which is rewritten to
match), `headers`, `trailers` (after a chunked body), `keep_alive`, `remote_addr`, `content_length` (`0` no body, `-1`
chunked), `body`.
Body: `request_read_body(req)` reads the whole body (bounded by `max_body_bytes`) into the request arena and caches
it in `req.body` (nil until then); or stream with `request_read(req, buf)`. `Expect: 100-continue` is answered
automatically on the first body read (never once the response head is out); if a handler never reads the body, no
`100` is sent and the connection is closed after the response.

**Headers**: `headers_get`, `headers_get_all`, `headers_has`, `headers_add`, `headers_set`, `headers_delete`;
names are case-insensitive, multiple values are kept in order (`Set-Cookie`). `add`/`set` copy into the Headers'
allocator (`context.allocator` for a zero-value `Headers`) and `delete`/`destroy` free those copies, so a standalone
`Headers` can be used safely. `Request.headers` and `Request.trailers` borrow from the request arena: read them, do
not destroy them. Headers with invalid names/values (e.g. CR/LF) are **silently dropped** when serialized.

**Response** (`res`): `res.status` (typed; `response_status_code(res)` gives the number), `res.headers`,
`response_write` / `response_write_string` (buffered; `Content-Length` is computed), `response_write_chunk`
(streaming `Transfer-Encoding: chunked`, sent immediately; close-delimited on HTTP/1.0). Inspection for middleware:
`res.headers_sent` (status/headers are on the wire; later changes to them have no effect) and `res.bytes_written`
(all bytes sent so far, framing included). `response_write` after the head went out is buffered until the next
chunk or the end; writes after `response_end` are discarded. Bodies are suppressed automatically for `HEAD`, `1xx`,
`204`, `205`, `304`. `Date` and `Connection` are managed for you; `Content-Length`/`Transfer-Encoding` set by a handler
are ignored (except `Content-Length` on `HEAD`/`304`, and none is sent for a 2xx answer to `CONNECT`). Status
constants and `status_reason` cover 100-511.

**Memory**: request data, `request_read_body` results and `headers_get_all` results live in a per-request arena that is
reset after the response. Do not keep slices past the handler. The thread's `context.temp_allocator` is *not* the
arena (it is freed after each request, and a handler may call `free_all(context.temp_allocator)` itself).
`context.allocator` inside a handler is the long-lived server allocator: free what you allocate with it.

## Server options

Set fields on the `Server` value before `server_listen` / `server_start`. A field left at `0` gets the default below
(`server_init` is optional); a negative timeout means "no timeout".

| Field | Default | Meaning |
|---|---|---|
| `address` | none | `"host:port"`, `":port"` (all IPv4 interfaces) or `"[::1]:port"` for `server_listen` |
| `max_request_line_bytes` | 8 KiB | longer request line -> `414` |
| `max_header_bytes` | 64 KiB | whole head (request line + headers), also trailers -> `431` |
| `max_body_bytes` | 8 MiB | decoded body -> `413` |
| `max_drain_bytes` | 64 KiB | unread body discarded to keep a connection alive; otherwise it is closed |
| `read_header_timeout` | 10 s | total time for a request head, from its first byte -> `408` |
| `read_timeout` | 30 s | each wait for body bytes -> `408`; also the grace before a body slower than 1 KiB/s is cut off |
| `write_timeout` | 30 s | grace before a response piece (16 KiB) slower than 1 KiB/s is abandoned |
| `idle_timeout` | 5 s | keep-alive connection waiting for the next request (closed silently) |
| `worker_count` | 8 | fixed number of handler threads; each serves one connection at a time |
| `max_pending` | 128 | accepted connections waiting for a worker before `accept` backs off |
| `allocator` | `context.allocator` | long-lived server structures (`server_init(..., allocator)`) |

## Operational boundaries

- **HTTP/1.1 only** (HTTP/1.0 is tolerated). No HTTP/2 or HTTP/3.
- **No built-in TLS.** Terminate TLS in a reverse proxy.
- **Bounded thread-per-active-connection model:** each active connection occupies one of `worker_count` threads.
- **A handler panic terminates the process.**
- **On the public internet, run it behind a reverse proxy such as Caddy or Nginx** (TLS, per-IP limits, slow-client buffering).

## Concurrency model and limitations

- A worker is tied to a connection while it is open, so `worker_count` bounds simultaneously active connections.
  When every worker is busy and a new connection is queued, one idle keep-alive connection (idle for at least
  100 ms) is closed silently to free its worker, so idle browser tabs cannot starve new clients (RFC 9112 §9.8).
- Slow clients are bounded in time (head: `read_header_timeout`; body and response: minimum 1 KiB/s after the
  grace period; lingering close: 100 ms), but many of them can still occupy all workers. There is no per-IP
  limit or connection-age cap and no reactor: put a reverse proxy in front on the open internet.
- A handler that panics takes the process down; add recovery in your framework. `shutdown` waits for handlers to
  return, so handlers must not block forever.
- `shutdown` relies on a receive timeout on the listening socket; on Windows `accept` ignores it, so the acceptor
  only notices shutdown after the next connection. Linux/macOS/BSD are the tested platforms.
- A server value can be restarted with `server_listen`/`server_start` after `shutdown`.

`shutdown(&server, timeout)` stops accepting, closes idle keep-alive connections, lets in-flight handlers finish,
and joins every thread. If `timeout` passes first, remaining sockets are shut down and it returns `false`.

## Protocol behaviour

- Request line: `METHOD SP target SP HTTP/1.x`; all four target forms; `HTTP/1.0` (keep-alive only when asked);
  other major versions -> `505`. `Host` is mandatory for 1.1: missing, duplicate or invalid -> `400`.
- Rejected with `400` and the connection closed: both `Transfer-Encoding` and `Content-Length`; differing or non-digit
  `Content-Length`; `chunked` not the final (or repeated) coding; whitespace before the header colon; bare CR/LF;
  `obs-fold`; NUL/control bytes; bytes sent right after `CONNECT` or `Connection: upgrade` requests before the server answers (RFC 9931).
  Other transfer codings -> `501`; unknown `Expect` -> `417`.
- Chunked bodies: hex sizes, extensions ignored, strict CRLF, trailers collected in `req.trailers`.
- `CONNECT` and `Connection: upgrade` requests are parsed but the library never switches protocols; the connection is closed
  after the response.

## Development

```sh
make test            # odin test http -vet (unit + TCP integration tests, leak/bad-free checked)
make check           # odin check on library and example
make build-example   # build/example_app
make run-example     # PORT=8080 (default) make run-example
```

Try the example:

```sh
curl -i 'localhost:8080/?x=1'
curl -i 'localhost:8080/whoami?a=b'      # request fields a router would use
curl -T bigfile -X POST localhost:8080/upload   # streamed request body
curl -d hello localhost:8080/echo
curl -H 'Transfer-Encoding: chunked' -d hello localhost:8080/echo
curl -N localhost:8080/stream
curl -I localhost:8080/echo
curl -i -X DELETE localhost:8080/resource
curl localhost:8080/slow &  kill -TERM <pid>   # response still completes
```

The example handles signals through `core:sys/posix`, so it targets Linux/macOS/BSD.

## License & Disclaimer

Released under the [MIT License](LICENSE). The software is provided "AS IS", without warranty of any kind, and the
authors are not liable for any claim, damages or other liability arising from its use. There is no SLA or support
commitment. To report a vulnerability see [SECURITY.md](SECURITY.md).
