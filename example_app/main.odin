// Example consumer of the http library, imported exactly as an external project would:
//   odin build example_app -collection:lib=.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:sync"
import "core:sys/posix"
import "core:time"

import "lib:http"

// State a router/engine would own. It reaches handlers through Handler.ctx instead of globals.
App_Context :: struct {
	name:     string,
	started:  time.Time,
	requests: int, // atomic
}

stop_requested: bool // set from the signal handler

on_signal :: proc "c" (_: posix.Signal) {
	sync.atomic_store(&stop_requested, true)
}

// Hand-rolled dispatch: a Gin-style router would replace this switch.
handle :: proc(ctx: rawptr, req: ^http.Request, res: ^http.Response) {
	app := cast(^App_Context)ctx
	sync.atomic_add(&app.requests, 1)

	switch req.path {
	case "/":
		if req.method != .GET {method_not_allowed(res, "GET");return}
		root(app, req, res)
	case "/headers":
		if req.method != .GET {method_not_allowed(res, "GET");return}
		headers_demo(req, res)
	case "/echo":
		#partial switch req.method {
		case .POST:
			echo(req, res)
		case .HEAD:
			// Same handler as GET would have: the library sends the headers (incl. Content-Length) but no body.
			http.headers_set(&res.headers, "Content-Type", "text/plain")
			http.response_write_string(res, "echo endpoint: POST a body here\n")
		case:
			method_not_allowed(res, "POST, HEAD")
		}
	case "/whoami":
		if req.method != .GET {method_not_allowed(res, "GET");return}
		whoami(req, res)
	case "/upload":
		if req.method != .POST {method_not_allowed(res, "POST");return}
		upload(req, res)
	case "/stream":
		if req.method != .GET {method_not_allowed(res, "GET");return}
		http.headers_set(&res.headers, "Content-Type", "text/plain")
		for i in 1 ..= 5 {
			http.response_write_chunk(res, transmute([]byte)fmt.tprintf("chunk %d of 5\n", i))
			time.sleep(200 * time.Millisecond)
		}
	case "/resource":
		if req.method != .DELETE {method_not_allowed(res, "DELETE");return}
		res.status = .No_Content // body, if any, is suppressed automatically
	case "/slow":
		if req.method != .GET {method_not_allowed(res, "GET");return}
		time.sleep(3 * time.Second)
		http.response_write_string(res, "slow response finished\n")
	case:
		res.status = .Not_Found
		http.response_write_string(res, "not found\n")
	}
}

method_not_allowed :: proc(res: ^http.Response, allow: string) {
	res.status = .Method_Not_Allowed
	http.headers_set(&res.headers, "Allow", allow)
	http.response_write_string(res, "method not allowed\n")
}

root :: proc(app: ^App_Context, req: ^http.Request, res: ^http.Response) {
	host, _ := http.headers_get(req.headers, "host")
	ua, _ := http.headers_get(req.headers, "user-agent")
	http.headers_set(&res.headers, "Content-Type", "text/plain")
	http.response_write_string(
		res,
		fmt.tprintf(
			"%s\nuptime: %v\nrequests: %d\npath: %s\nraw_path: %s\nraw_query: %s\nHost: %s\nUser-Agent: %s\n",
			app.name, time.since(app.started), sync.atomic_load(&app.requests), req.path, req.raw_path, req.raw_query, host, ua,
		),
	)
}

headers_demo :: proc(req: ^http.Request, res: ^http.Response) {
	accepts := http.headers_get_all(req.headers, "ACCEPT") // lookup is case-insensitive, multi-valued
	http.headers_set(&res.headers, "Content-Type", "text/plain")
	http.headers_set(&res.headers, "Cache-Control", "no-store")
	http.headers_add(&res.headers, "Set-Cookie", "session=abc123; HttpOnly")
	http.headers_add(&res.headers, "Set-Cookie", "theme=dark; Path=/")
	http.headers_add(&res.headers, "X-Demo", "temporary")
	http.headers_delete(&res.headers, "x-demo")
	http.response_write_string(res, fmt.tprintf("request headers: %d\naccept values: %v\n", len(req.headers.list), accepts))
	for h in req.headers.list {
		http.response_write_string(res, fmt.tprintf("  %s: %s\n", h.name, h.value))
	}
}

// Everything a router/context needs from the request, plus what a logging middleware can read from the response.
whoami :: proc(req: ^http.Request, res: ^http.Response) {
	http.headers_set(&res.headers, "Content-Type", "text/plain")
	http.response_write_string(
		res,
		fmt.tprintf(
			"method: %v (%s)\nproto: HTTP/%d.%d\nraw_target: %s\nraw_path: %s\npath: %s\nraw_query: %s\nhost: %s\nremote_addr: %v\ncontent_length: %d\nkeep_alive: %v\n" +
			"status so far: %d, headers_sent: %v, bytes_written: %d\n",
			req.method, req.method_raw, req.proto_major, req.proto_minor, req.raw_target, req.raw_path, req.path,
			req.raw_query, req.host, req.remote_addr, req.content_length, req.keep_alive,
			http.response_status_code(res), res.headers_sent, res.bytes_written,
		),
	)
}

// Streams the request body in small reads (no whole-body buffering) and reports its size and any trailers.
upload :: proc(req: ^http.Request, res: ^http.Response) {
	buf: [1024]byte
	total := 0
	for {
		n, err := http.request_read(req, buf[:])
		if err != .None {
			status, ok := http.parse_error_status(err)
			res.status = status if ok else .Bad_Request
			return
		}
		if n == 0 {break}
		total += n
	}
	http.headers_set(&res.headers, "Content-Type", "text/plain")
	http.response_write_string(res, fmt.tprintf("received %d bytes, %d trailers\n", total, len(req.trailers.list)))
}

echo :: proc(req: ^http.Request, res: ^http.Response) {
	// Fixed-length or chunked bodies read the same way; `Expect: 100-continue` is answered on first read.
	body, err := http.request_read_body(req)
	if err != .None {
		status, ok := http.parse_error_status(err)
		res.status = status if ok else .Bad_Request // e.g. 413 when the body exceeds max_body_bytes
		return
	}
	http.headers_set(&res.headers, "Content-Type", "application/octet-stream")
	http.response_write(res, body)
}

main :: proc() {
	port := 8080
	if len(os.args) > 1 {
		p, ok := strconv.parse_int(os.args[1])
		if !ok || p < 0 || p > 65535 {
			fmt.eprintln("usage: example_app [port]")
			os.exit(2)
		}
		port = p
	}

	app := App_Context {
		name    = "odin-http example",
		started = time.now(),
	}
	// A zero-value Server is fine: every unset field gets a safe default. Only the interesting ones are set here.
	server := http.Server {
		address       = fmt.tprintf("127.0.0.1:%d", port),
		handler       = http.Handler{handle = handle, ctx = &app},
		max_body_bytes = 1024 * 1024, // 413 above 1 MiB (try POSTing more to /echo)
		worker_count  = 4,
	}
	if err := http.server_listen(&server); err != nil {
		fmt.eprintln("listen failed:", err)
		os.exit(1)
	}
	fmt.printf("listening on http://%v\n", http.server_endpoint(&server))

	posix.signal(.SIGINT, on_signal)
	posix.signal(.SIGTERM, on_signal)
	for !sync.atomic_load(&stop_requested) {
		time.sleep(50 * time.Millisecond)
	}

	fmt.println("shutting down...")
	if http.shutdown(&server, 5 * time.Second) {
		fmt.println("bye")
	} else {
		fmt.println("forced shutdown: some connections did not finish within 5s")
	}
}
