package http

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

// What a handler fills in. Header strings are cloned into the per-request allocator.
Response :: struct {
	status:        Status,
	headers:       Headers,
	body:          [dynamic]byte, // buffered body; Content-Length is computed automatically
	headers_sent:  bool, // status line + headers are on the wire: status/headers can no longer change
	bytes_written: int, // every byte handed to the transport so far (head + body framing included)

	_conn:       ^Conn,
	_req:        ^Request,
	_alloc:      Allocator,
	_chunked:    bool,
	_close_delimited: bool,
	_ended:      bool,
	_close:      bool, // connection must close after this response
	_failed:     bool,
	_stream_len: int, // bytes streamed to a HEAD / bodiless response (not sent)
}

response_init :: proc(res: ^Response, conn: ^Conn, req: ^Request, allocator: Allocator) {
	res^ = {}
	res.status = .OK
	res._conn, res._req, res._alloc = conn, req, allocator
	headers_init(&res.headers, allocator)
	res.body = make([dynamic]byte, allocator)
}

// Numeric status for logging middleware (`res.status` is the typed enum).
response_status_code :: proc(res: ^Response) -> int {
	return int(u16(res.status))
}

response_write :: proc(res: ^Response, data: []byte) {
	append(&res.body, ..data)
}

response_write_string :: proc(res: ^Response, s: string) {
	append(&res.body, s)
}

// Does this response carry no body bytes on the wire?
_suppressed :: proc(res: ^Response) -> bool {
	return res._req.method == .HEAD || status_forbids_body(res.status)
}

_send :: proc(res: ^Response, data: []byte) -> Write_Error {
	if res._failed {return .Other}
	c := res._conn
	if e := c.write_proc(c.io, data); e != .None {
		res._failed = true
		res._close = true
		return e
	}
	res.bytes_written += len(data)
	return .None
}

Framing :: enum {
	Length, // Content-Length known
	Chunked,
	Until_Close,
}

// Serialize status line + headers. Framing headers are always generated here, never taken from the handler
// (except Content-Length on HEAD / 304, which describes a representation we do not send).
_build_head :: proc(res: ^Response, framing: Framing, body_len: int) -> []byte {
	req := res._req
	code := u16(res.status)
	if code < 100 || code > 999 {res.status = .Internal_Server_Error;code = 500}

	user_cl, has_user_cl := headers_get(res.headers, "content-length")
	if has_user_cl && !(req.method == .HEAD || res.status == .Not_Modified) {has_user_cl = false}
	if has_user_cl {
		if _, ok := _parse_digits(user_cl); !ok {has_user_cl = false}
	}

	if !req.keep_alive || _conn_stopping(res._conn) || _conn_yield(res._conn) || headers_has_token(res.headers, "connection", "close") ||
	   framing == .Until_Close || !request_body_reusable(req) {
		res._close = true
	}

	b := strings.builder_make(0, 256, res._alloc)
	fmt.sbprintf(&b, "HTTP/1.1 %d %s\r\n", code, status_reason(res.status))

	for h in res.headers.list {
		if !is_token(h.name) || !is_valid_field_value(h.value) {continue} // never allow response splitting
		if strings.equal_fold(h.name, "content-length") ||
		   strings.equal_fold(h.name, "transfer-encoding") ||
		   strings.equal_fold(h.name, "connection") {continue}
		fmt.sbprintf(&b, "%s: %s\r\n", h.name, h.value)
	}
	if !headers_has(res.headers, "date") {
		fmt.sbprintf(&b, "Date: %s\r\n", http_date(time.now(), res._alloc))
	}
	if res._close {
		strings.write_string(&b, "Connection: close\r\n")
	} else if req.version == .HTTP_1_0 {
		strings.write_string(&b, "Connection: keep-alive\r\n")
	}

	switch {
	case code < 200 || code == 204: // MUST NOT carry framing headers
	case has_user_cl:
		fmt.sbprintf(&b, "Content-Length: %s\r\n", user_cl)
	case framing == .Chunked:
		strings.write_string(&b, "Transfer-Encoding: chunked\r\n")
	case req.method == .CONNECT && code / 100 == 2: // RFC 9110 §9.3.6
	case framing == .Length && res.status != .Not_Modified:
		fmt.sbprintf(&b, "Content-Length: %d\r\n", body_len)
	}
	strings.write_string(&b, "\r\n")
	return b.buf[:]
}

// Will the request body leave the connection reusable once the handler is done?
request_body_reusable :: proc(req: ^Request) -> bool {
	b := &req._body
	if req.body_kind == .None || b.state == .Done {return true}
	if b.expect_continue && !b.continue_sent {return false}
	return !(req.body_kind == .Fixed && b.remaining > req._conn.limits.max_drain_bytes)
}

// Stream one chunk. The first call commits the head (Transfer-Encoding: chunked; close-delimited on HTTP/1.0).
// Anything already passed to `response_write` is sent first. Each call hits the wire immediately.
response_write_chunk :: proc(res: ^Response, data: []byte) -> Write_Error {
	if res._ended {return .Other}
	if _suppressed(res) {
		res._stream_len += len(data)
		return .None
	}
	out := make([dynamic]byte, res._alloc)
	if !res.headers_sent {
		res._chunked = res._req.version == .HTTP_1_1
		res._close_delimited = !res._chunked
		head := _build_head(res, .Chunked if res._chunked else .Until_Close, 0)
		append(&out, ..head)
		res.headers_sent = true
	}
	payload := data
	if len(res.body) > 0 {
		append(&res.body, ..data)
		payload = res.body[:]
	}
	if res._chunked {
		chunked_append(&out, payload)
	} else {
		append(&out, ..payload)
	}
	clear(&res.body)
	if len(out) == 0 {return .None}
	return _send(res, out[:])
}

// Finish the response. Called by the server after the handler returns; safe to call earlier and more than once.
response_end :: proc(res: ^Response) -> Write_Error {
	if res._ended {return .None if !res._failed else .Other}
	res._ended = true

	if res.headers_sent {
		out := make([dynamic]byte, res._alloc)
		if len(res.body) > 0 {
			if res._chunked {chunked_append(&out, res.body[:])} else {append(&out, ..res.body[:])}
		}
		if res._chunked {append(&out, CHUNKED_END)}
		if len(out) == 0 {return .None}
		return _send(res, out[:])
	}

	body_len := len(res.body) + res._stream_len
	if res.status == .Reset_Content {body_len = 0} // RFC 9110 §15.3.6: no content
	head := _build_head(res, .Length, body_len)
	res.headers_sent = true
	if _suppressed(res) {return _send(res, head)}
	out := make([dynamic]byte, 0, len(head) + len(res.body), res._alloc)
	append(&out, ..head)
	append(&out, ..res.body[:])
	return _send(res, out[:])
}

// Bodyless error response for protocol failures; the connection is always closed afterwards.
write_error_response :: proc(c: ^Conn, status: Status, allocator: Allocator) {
	s := fmt.aprintf(
		"HTTP/1.1 %d %s\r\nDate: %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
		u16(status), status_reason(status), http_date(time.now(), allocator),
		allocator = allocator,
	)
	c.write_proc(c.io, transmute([]byte)s)
}

// Per-thread cache: the date string only changes once a second.
@(thread_local) _date_sec: i64
@(thread_local) _date_buf: [29]byte

// IMF-fixdate (RFC 9110 §5.6.7), e.g. "Sun, 06 Nov 1994 08:49:37 GMT".
http_date :: proc(t: time.Time, allocator: Allocator) -> string {
	sec := t._nsec / i64(time.Second)
	if sec != _date_sec || _date_buf[3] != ',' {
		days := [?]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
		months := [?]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
		y, m, d := time.date(t)
		hh, mm, ss := time.clock(t)
		str := fmt.bprintf(_date_buf[:], "%s, %02d %s %04d %02d:%02d:%02d GMT", days[int(time.weekday(t))], d, months[int(m) - 1], y, hh, mm, ss)
		assert(len(str) == len(_date_buf)) // years 0000-9999 always give 29 bytes
		_date_sec = sec
	}
	return strings.clone(string(_date_buf[:]), allocator)
}

// Fairness: after FAIR_YIELD_REQUESTS a busy keep-alive connection hands its worker to a queued connection.
FAIR_YIELD_REQUESTS :: 100
_conn_yield :: proc(c: ^Conn) -> bool {
	return c.waiting != nil && c.served >= FAIR_YIELD_REQUESTS && sync.atomic_load(c.waiting) > 0
}

_conn_stopping :: proc(c: ^Conn) -> bool {
	return c.stopping != nil && sync.atomic_load(c.stopping)
}
