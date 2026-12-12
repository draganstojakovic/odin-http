package http

import "core:strings"

Chunk_State :: enum {
	Size,
	Data,
	Data_CRLF,
	Trailers,
	Done,
}

Body_State :: struct {
	state:           Chunk_State,
	remaining:       int, // Content-Length bytes left, or bytes left in the current chunk
	total:           int, // decoded bytes accepted so far
	trailer_bytes:   int,
	expect_continue: bool,
	continue_sent:   bool,
}

// Decide how the request body is framed (RFC 9112 §6) and reject every ambiguous combination.
_resolve_framing :: proc(req: ^Request, lim: ^Limits, trailing_bytes: int) -> Parse_Error {
	has_te, has_cl := false, false
	for h in req.headers.list {
		if strings.equal_fold(h.name, "transfer-encoding") {has_te = true}
		if strings.equal_fold(h.name, "content-length") {has_cl = true}
	}
	if has_te && has_cl {return .Bad_Request} // classic request-smuggling vector

	b := &req._body
	b.state = .Done
	if has_te {
		if req.version == .HTTP_1_0 {return .Bad_Request}
		count, chunked_count, last_chunked := 0, 0, false
		for h in req.headers.list {
			if !strings.equal_fold(h.name, "transfer-encoding") {continue}
			rest := h.value
			for part in strings.split_iterator(&rest, ",") {
				coding := strings.trim(part, " \t")
				if len(coding) == 0 {continue}
				count += 1
				last_chunked = strings.equal_fold(coding, "chunked")
				if last_chunked {chunked_count += 1}
			}
		}
		if count == 0 || !last_chunked || chunked_count != 1 {return .Bad_Request}
		if count > 1 {return .Not_Implemented} // e.g. "gzip, chunked": no content-coding support
		req.body_kind = .Chunked
		req.content_length = -1
		b.state = .Size
	} else if has_cl {
		n := -1
		for h in req.headers.list {
			if !strings.equal_fold(h.name, "content-length") {continue}
			rest := h.value
			for part in strings.split_iterator(&rest, ",") {
				v, ok := _parse_digits(strings.trim(part, " \t"))
				if !ok || (n >= 0 && v != n) {return .Bad_Request}
				n = v
			}
		}
		if n < 0 {return .Bad_Request}
		if n > lim.max_body_bytes {return .Body_Too_Large}
		req.content_length = i64(n)
		if n > 0 {
			req.body_kind = .Fixed
			b.state = .Data
			b.remaining = n
		}
	}

	// Expect (RFC 9110 §10.1.1)
	for h in req.headers.list {
		if !strings.equal_fold(h.name, "expect") {continue}
		if !strings.equal_fold(h.value, "100-continue") {return .Expectation_Failed}
		b.expect_continue = req.version == .HTTP_1_1 && req.body_kind != .None
	}

	// RFC 9931: nothing may follow CONNECT / Upgrade requests until we answer. We never switch protocols,
	// so these requests also end the connection after the response.
	if req.method == .CONNECT || (req.version == .HTTP_1_1 && headers_has(req.headers, "upgrade") && headers_has_token(req.headers, "connection", "upgrade")) {
		if req.body_kind != .None && req.method == .CONNECT {return .Bad_Request}
		if req.body_kind == .None && trailing_bytes > 0 {return .Bad_Request}
		req.keep_alive = false
	}
	return .None
}

// 1*DIGIT only (no sign, no spaces), at most 18 digits so it can never overflow.
_parse_digits :: proc(s: string) -> (n: int, ok: bool) {
	if len(s) == 0 || len(s) > 18 {return}
	for c in transmute([]byte)s {
		if c < '0' || c > '9' {return}
		n = n * 10 + int(c - '0')
	}
	return n, true
}

// Read the next line (without CRLF) from the connection. The slice aliases the reader buffer.
_read_line :: proc(c: ^Conn, max: int) -> (line: []byte, err: Parse_Error) {
	rd := &c.rd
	for {
		data := reader_buffered(rd)
		for i in 0 ..< len(data) {
			if data[i] == '\n' {
				if i > max {return nil, .Bad_Request}
				if i == 0 || data[i - 1] != '\r' {return nil, .Bad_Request}
				line = data[:i - 1]
				for ch in line {
					if ch == '\r' || ch == 0 {return nil, .Bad_Request}
				}
				rd.pos += i + 1
				return line, .None
			}
		}
		if len(data) > max {return nil, .Bad_Request}
		if e := reader_fill(rd, .Body); e != .None {return nil, _map_body_io(e)}
	}
}

_map_body_io :: proc(e: Io_Error) -> Parse_Error {
	switch e {
	case .None:    return .None
	case .Closed:  return .Closed
	case .Timeout: return .Timeout
	case .Other:   return .Io
	}
	return .Io
}

// Copy up to len(dst) buffered bytes, filling from the socket first if nothing is buffered.
_read_raw :: proc(c: ^Conn, dst: []byte) -> (int, Parse_Error) {
	rd := &c.rd
	if len(reader_buffered(rd)) == 0 {
		if e := reader_fill(rd, .Body); e != .None {return 0, _map_body_io(e)}
	}
	n := copy(dst, reader_buffered(rd))
	rd.pos += n
	return n, .None
}

// Incrementally read the decoded request body. `n == 0, err == .None` means end of body.
// The first call sends `100 Continue` when the client asked for it.
request_read :: proc(req: ^Request, buf: []byte) -> (n: int, err: Parse_Error) {
	b := &req._body
	c := req._conn
	if req.body_kind == .None || b.state == .Done || len(buf) == 0 {return 0, .None}

	if b.expect_continue && !b.continue_sent {
		if req._res != nil && req._res.headers_sent {return 0, .Io} // too late: a 100 would corrupt the response
		b.continue_sent = true
		if c.write_proc(c.io, transmute([]byte)string("HTTP/1.1 100 Continue\r\n\r\n")) != .None {return 0, .Io}
	}

	for {
		switch b.state {
		case .Done:
			return 0, .None

		case .Data:
			if req.body_kind == .Fixed {
				n, err = _read_raw(c, buf[:min(len(buf), b.remaining)])
				b.remaining -= n
				b.total += n
				if err == .Closed {err = .Bad_Request} // truncated body
				if err == .None && b.remaining == 0 {b.state = .Done}
				return
			}
			n, err = _read_raw(c, buf[:min(len(buf), b.remaining)])
			b.remaining -= n
			if err == .Closed {err = .Bad_Request}
			if err != .None {return}
			if b.remaining == 0 {b.state = .Data_CRLF}
			return

		case .Size:
			line, e := _read_line(c, 1024)
			if e != .None {return 0, .Bad_Request if e == .Closed else e}
			// chunk-size [ BWS ";" ext ]: extensions are ignored but must be free of control bytes
			hex := string(line)
			if semi := strings.index_byte(hex, ';'); semi >= 0 {
				for ch in transmute([]byte)hex[semi:] {
					if (ch < 0x20 && ch != '\t') || ch == 0x7f {return 0, .Bad_Request}
				}
				hex = strings.trim_right(hex[:semi], " \t")
			}
			if len(hex) == 0 || len(hex) > 15 {return 0, .Bad_Request}
			size := 0
			for ch in transmute([]byte)hex {
				d, ok := hex_val(ch)
				if !ok {return 0, .Bad_Request}
				size = size << 4 | d
			}
			if size > req_remaining_budget(c, b) {return 0, .Body_Too_Large}
			b.total += size
			if size == 0 {
				b.state = .Trailers
			} else {
				b.remaining = size
				b.state = .Data
			}

		case .Data_CRLF:
			crlf := [2]byte{'\r', '\n'}
			for i in 0 ..< 2 {
				one: [1]byte
				got, e := _read_raw(c, one[:])
				if e != .None {return 0, .Bad_Request if e == .Closed else e}
				if got != 1 || one[0] != crlf[i] {return 0, .Bad_Request}
			}
			b.state = .Size

		case .Trailers:
			line, e := _read_line(c, c.limits.max_header_bytes)
			if e != .None {return 0, .Bad_Request if e == .Closed else e}
			b.trailer_bytes += len(line) + 2
			if b.trailer_bytes > c.limits.max_header_bytes {return 0, .Header_Too_Large}
			if len(line) == 0 {
				b.state = .Done
				return 0, .None
			}
			name, value, ok := parse_header_line(string(line))
			if !ok {return 0, .Bad_Request}
			a := req._alloc
			_headers_push(&req.trailers, strings.clone(name, a), strings.clone(value, a))
		}
	}
}

req_remaining_budget :: proc(c: ^Conn, b: ^Body_State) -> int {
	return c.limits.max_body_bytes - b.total
}

// Read the whole decoded body (bounded by `max_body_bytes`).
// The body lives in `allocator`, by default the request's arena (valid until the handler returns).
request_read_body :: proc(req: ^Request, allocator := Allocator{}) -> (body: []byte, err: Parse_Error) {
	if req.body_kind == .None {return nil, .None}
	if req.body != nil {return req.body, .None}
	allocator := allocator
	if allocator.procedure == nil {allocator = req._alloc}
	if allocator.procedure == nil {allocator = context.temp_allocator}
	out := make([dynamic]byte, 0, min(req._body.remaining, 64 * 1024), allocator)
	tmp: [4096]byte
	for {
		n, e := request_read(req, tmp[:])
		if e != .None {return nil, e}
		if n == 0 {break}
		append(&out, ..tmp[:n])
	}
	req.body = out[:]
	if req.body == nil {req.body = {}} // an empty chunked body is still "read"
	return req.body, .None
}

// Discard whatever is left of the body so the connection can be reused.
// Returns false when it would take more than `limit` bytes (or is impossible): close instead.
request_drain :: proc(req: ^Request, limit: int) -> bool {
	b := &req._body
	if req.body_kind == .None || b.state == .Done {return true}
	if b.expect_continue && !b.continue_sent {return false} // client is still waiting for 100; never sent the body
	if req.body_kind == .Fixed && b.remaining > limit {return false}
	tmp: [2048]byte
	drained := 0
	for {
		n, err := request_read(req, tmp[:])
		if err != .None {return false}
		if n == 0 {return true}
		drained += n
		if drained > limit {return false}
	}
}

// Append one chunk frame (size CRLF data CRLF) to `out`. A zero-length `data` is skipped; use `chunked_end`.
chunked_append :: proc(out: ^[dynamic]byte, data: []byte) {
	if len(data) == 0 {return}
	hexchars := "0123456789abcdef"
	digits: [16]byte
	i := len(digits)
	for n := len(data); n > 0; n >>= 4 {
		i -= 1
		digits[i] = hexchars[n & 0xf]
	}
	append(out, ..digits[i:])
	append(out, '\r', '\n')
	append(out, ..data)
	append(out, '\r', '\n')
}

CHUNKED_END :: "0\r\n\r\n"
