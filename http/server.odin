package http

import "core:net"

Handler_Proc :: #type proc(ctx: rawptr, req: ^Request, res: ^Response)

// A handler plus the state it needs (Odin procs cannot capture). A router/engine passes itself as `ctx`.
Handler :: struct {
	handle: Handler_Proc,
	ctx:    rawptr,
}

Write_Proc :: #type proc(io: rawptr, data: []byte) -> Write_Error

// One client connection: buffered reader, writer, limits.
Conn :: struct {
	rd:          Reader,
	write_proc:  Write_Proc,
	io:          rawptr,
	limits:      Limits,
	force_close: bool, // set while the server is shutting down
	remote:      net.Endpoint,
}

// Serve exactly one request. Everything transient is allocated from `alloc` (reset it afterwards).
// Returns whether the connection may be reused.
serve_one :: proc(c: ^Conn, h: Handler, alloc: Allocator) -> (keep_alive: bool) {
	req: Request
	if perr := read_request(&c.rd, &c.limits, &req, alloc); perr != .None {
		if status, ok := parse_error_status(perr); ok {
			write_error_response(c, status, alloc)
		}
		return false
	}
	req._conn = c
	req.remote = c.remote

	res: Response
	response_init(&res, c, &req, alloc)
	if h.handle != nil {
		h.handle(h.ctx, &req, &res)
	} else {
		res.status = .Not_Found
	}
	if response_end(&res) != .None {return false}
	if res._close || res._close_delimited {return false}
	return request_drain(&req, c.limits.max_drain_bytes)
}
