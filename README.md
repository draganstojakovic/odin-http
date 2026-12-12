# odin-http

A small, dependency-free HTTP/1.1 server library for Odin (`package http`), plus a runnable example app.
It implements wire syntax, framing and connection handling (RFC 9110, 9112, 9931) and **nothing above that**:
no routing, middleware, templates, cookies/sessions or JSON. Build those in a framework that imports this package.

- Only `base:` and `core:` are used.
- Bounded worker-thread pool (no thread per connection); blocking handlers (database drivers etc.) are fine.
- Per-request arena, reset after every request, so memory stays flat on keep-alive connections.
- Hardened parser: request-smuggling defenses, size limits, timeouts, graceful shutdown.

Tested with Odin `dev-2026-12`.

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

## Minimal server

```odin
handle :: proc(ctx: rawptr, req: ^http.Request, res: ^http.Response) {
	http.response_write_string(res, "hello\n")
}

main :: proc() {
	s: http.Server
	http.server_init(&s, http.Handler{handle = handle})
	http.server_start(&s, net.Endpoint{net.IP4_Loopback, 8080})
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

http.server_init(&server, http.Handler{handle = engine_dispatch, ctx = &engine})
```

See `example_app/main.odin` for a hand-written dispatcher using `App_Context`.

## API summary

**Request** (`req`): `method` (enum, `.Custom` for other tokens), `method_raw`, `version`, `target` (as received),
`target_form` (origin/absolute/authority/asterisk), `raw_path`, `path` (percent-decoded, not dot-segment
normalised), `raw_query`, `host`, `headers`, `trailers` (after a chunked body), `keep_alive`, `remote`.
Body: `request_read_body(req)` (whole body, bounded by `max_body_bytes`), or `request_read(req, buf)` to stream.
`Expect: 100-continue` is answered automatically on the first body read; if a handler never reads the body, no
`100` is sent and the connection is closed after the response.

**Headers**: `headers_get`, `headers_get_all`, `headers_has`, `headers_add`, `headers_set`, `headers_delete`;
names are case-insensitive, multiple values are kept in order (`Set-Cookie`). Added strings are copied into the
per-request allocator. Headers with invalid names/values (e.g. CR/LF) are silently dropped when serialized.

**Response** (`res`): `res.status`, `res.headers`, `response_write` / `response_write_string` (buffered; `Content-Length`
is computed), `response_write_chunk` (streaming `Transfer-Encoding: chunked`, sent immediately; close-delimited
on HTTP/1.0). Bodies are suppressed automatically for `HEAD`, `1xx`, `204`, `304`. `Date` and `Connection` are
managed for you; `Content-Length`/`Transfer-Encoding` set by a handler are ignored (except `Content-Length` on
`HEAD`/`304`). Status constants and `status_reason` cover 100-511.

## Server options

Set fields after `server_init`, before `server_start`.

| Field | Default | Meaning |
|---|---|---|
| `max_request_line_bytes` | 8 KiB | longer request line -> `414` |
| `max_header_bytes` | 64 KiB | whole head (request line + headers), also trailers -> `431` |
| `max_body_bytes` | 8 MiB | decoded body -> `413` |
| `max_drain_bytes` | 64 KiB | unread body discarded to keep a connection alive; otherwise it is closed |
| `read_header_timeout` | 10 s | total time for a request head, from its first byte -> `408` |
| `read_timeout` | 30 s | each wait for body bytes -> `408` |
| `write_timeout` | 30 s | each send |
| `idle_timeout` | 5 s | keep-alive connection waiting for the next request (closed silently) |
| `worker_count` | 8 | fixed number of handler threads; each serves one connection at a time |
| `max_pending` | 128 | accepted connections waiting for a worker before `accept` backs off |
| `allocator` | `context.allocator` | long-lived server structures (`server_init(..., allocator)`) |

Because a worker is tied to a connection while it is open, `worker_count` is also the number of simultaneously
active keep-alive clients; keep `idle_timeout` short.

`shutdown(&server, timeout)` stops accepting, closes idle keep-alive connections, lets in-flight handlers finish,
and joins every thread. If `timeout` passes first, remaining sockets are shut down and it returns `false`.

## Protocol behaviour

- Request line: `METHOD SP target SP HTTP/1.x`; all four target forms; `HTTP/1.0` (keep-alive only when asked);
  other major versions -> `505`. `Host` is mandatory for 1.1: missing, duplicate or invalid -> `400`.
- Rejected with `400` and the connection closed: both `Transfer-Encoding` and `Content-Length`; differing or non-digit
  `Content-Length`; `chunked` not the final (or repeated) coding; whitespace before the header colon; bare CR/LF;
  `obs-fold`; NUL/control bytes; bytes sent right after `CONNECT`/`Upgrade` before the server answers (RFC 9931).
  Other transfer codings -> `501`; unknown `Expect` -> `417`.
- Chunked bodies: hex sizes, extensions ignored, strict CRLF, trailers collected in `req.trailers`.
- `CONNECT` and `Upgrade` requests are parsed but the library never switches protocols; the connection is closed
  after the response.

## Development

```sh
make test            # odin test http -vet (unit + TCP integration tests, leak/bad-free checked)
make check           # odin check on library and example
make build-example   # build/example_app
make run-example     # PORT=8080 make run-example
```

Try the example:

```sh
curl -i localhost:8080/?x=1
curl -d hello localhost:8080/echo
curl -H 'Transfer-Encoding: chunked' -d hello localhost:8080/echo
curl -N localhost:8080/stream
curl -I localhost:8080/echo
curl -i -X DELETE localhost:8080/resource
curl localhost:8080/slow &  kill -TERM <pid>   # response still completes
```

The example handles signals through `core:sys/posix`, so it targets Linux/macOS/BSD.
