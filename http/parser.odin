package http

import "core:strings"

// Size/shape limits enforced while reading a request.
Limits :: struct {
	max_request_line_bytes: int, // -> 414
	max_header_bytes:       int, // whole head incl. request line -> 431
	max_body_bytes:         int, // decoded body -> 413
	max_drain_bytes:        int, // unread body we will discard to keep a connection alive
}

DEFAULT_LIMITS :: Limits {
	max_request_line_bytes = 8 * 1024,
	max_header_bytes       = 64 * 1024,
	max_body_bytes         = 8 * 1024 * 1024,
	max_drain_bytes        = 64 * 1024,
}

// What the reader is waiting for; lets the transport pick the right timeout.
Phase :: enum {
	Idle, // between requests, nothing buffered
	Head, // inside a request head
	Body,
}

Read_Proc :: #type proc(io: rawptr, buf: []byte, phase: Phase) -> (n: int, err: Io_Error)

// Buffered, pipelining-safe byte source.
Reader :: struct {
	buf:       [dynamic]byte,
	pos:       int,
	read_proc: Read_Proc,
	io:        rawptr,
}

reader_init :: proc(rd: ^Reader, read_proc: Read_Proc, io: rawptr, allocator := context.allocator) {
	rd.buf = make([dynamic]byte, 0, 4096, allocator)
	rd.pos = 0
	rd.read_proc = read_proc
	rd.io = io
}

reader_destroy :: proc(rd: ^Reader) {
	delete(rd.buf)
}

reader_buffered :: proc(rd: ^Reader) -> []byte {
	return rd.buf[rd.pos:]
}

// Pull more bytes from the transport. Existing buffered data is preserved.
reader_fill :: proc(rd: ^Reader, phase: Phase) -> Io_Error {
	if rd.pos == len(rd.buf) {
		clear(&rd.buf)
		rd.pos = 0
		if cap(rd.buf) > 64 * 1024 {shrink(&rd.buf, 4096)} // a big body must not pin memory for the connection's lifetime
	} else if rd.pos >= 8192 {
		n := copy(rd.buf[:], rd.buf[rd.pos:])
		resize(&rd.buf, n)
		rd.pos = 0
	}
	old := len(rd.buf)
	resize(&rd.buf, old + 4096)
	n, err := rd.read_proc(rd.io, rd.buf[old:], phase)
	resize(&rd.buf, old + n)
	if err != .None {return err}
	if n == 0 {return .Closed}
	return .None
}

_map_io :: proc(rd: ^Reader, e: Io_Error) -> Parse_Error {
	switch e {
	case .None:    return .None
	case .Closed:  return .Closed
	case .Timeout: return .Idle_Timeout if len(rd.buf) == rd.pos else .Timeout
	case .Other:   return .Io
	}
	return .Io
}

// Scan for the end of the request head (CRLF CRLF), rejecting bare CR/LF and NUL as soon as seen.
// Returns end > 0 (head length) when complete, 0 when more bytes are needed.
find_head_end :: proc(data: []byte, lim: ^Limits) -> (end: int, err: Parse_Error) {
	line_done := false
	for i in 0 ..< len(data) {
		if i + 1 > lim.max_header_bytes {return 0, .Header_Too_Large}
		switch data[i] {
		case 0:
			return 0, .Bad_Request
		case '\r':
			if i + 1 < len(data) && data[i + 1] != '\n' {return 0, .Bad_Request}
		case '\n':
			if i == 0 || data[i - 1] != '\r' {return 0, .Bad_Request}
			if !line_done {
				line_done = true
				if i - 1 > lim.max_request_line_bytes {return 0, .URI_Too_Long}
			}
			if i >= 3 && data[i - 3] == '\r' && data[i - 2] == '\n' {return i + 1, .None}
		}
		if !line_done && i > lim.max_request_line_bytes + 1 {return 0, .URI_Too_Long}
	}
	return 0, .None
}

// Read one request head off the wire. The returned slice aliases the reader buffer: copy before the next fill.
read_head :: proc(rd: ^Reader, lim: ^Limits) -> (head: []byte, err: Parse_Error) {
	blank := 0
	for {
		// RFC 9112 §2.2: tolerate (a few) empty lines before the request line.
		for rd.pos + 1 < len(rd.buf) && rd.buf[rd.pos] == '\r' && rd.buf[rd.pos + 1] == '\n' {
			rd.pos += 2
			blank += 1
			if blank > 8 {return nil, .Bad_Request}
		}
		data := rd.buf[rd.pos:]
		end, serr := find_head_end(data, lim)
		if serr != .None {return nil, serr}
		if end > 0 {
			rd.pos += end
			return data[:end], .None
		}
		if e := reader_fill(rd, .Head if len(data) > 0 else .Idle); e != .None {
			return nil, _map_io(rd, e)
		}
	}
}

// Read and fully parse a request head into `req` (strings live in `allocator`).
// Framing/body rules are applied by `_resolve_framing`.
read_request :: proc(rd: ^Reader, lim: ^Limits, req: ^Request, allocator := context.allocator) -> Parse_Error {
	head, err := read_head(rd, lim)
	if err != .None {return err}
	return parse_head(head, lim, req, allocator, len(rd.buf) - rd.pos)
}

parse_head :: proc(head: []byte, lim: ^Limits, req: ^Request, allocator: Allocator, trailing_bytes := 0) -> Parse_Error {
	text := strings.clone(string(head), allocator)
	text = text[:len(text) - 4] // CRLF CRLF
	lines := strings.split(text, "\r\n", allocator)

	req._alloc = allocator
	headers_init(&req.headers, allocator)
	headers_init(&req.trailers, allocator)

	if e := _parse_request_line(req, lines[0], allocator); e != .None {return e}

	for line in lines[1:] {
		name, value, ok := parse_header_line(line)
		if !ok {return .Bad_Request}
		_headers_push(&req.headers, name, value)
	}

	return _finish_head(req, lim, trailing_bytes)
}

_parse_request_line :: proc(req: ^Request, line: string, allocator: Allocator) -> Parse_Error {
	parts := strings.split(line, " ", allocator)
	if len(parts) != 3 {return .Bad_Request}
	method, target, ver := parts[0], parts[1], parts[2]
	if !is_token(method) || len(target) == 0 {return .Bad_Request}

	req.method_raw = method
	req.method = .Custom
	switch method {
	case "GET":     req.method = .GET
	case "HEAD":    req.method = .HEAD
	case "POST":    req.method = .POST
	case "PUT":     req.method = .PUT
	case "DELETE":  req.method = .DELETE
	case "CONNECT": req.method = .CONNECT
	case "OPTIONS": req.method = .OPTIONS
	case "TRACE":   req.method = .TRACE
	case "PATCH":   req.method = .PATCH
	}

	// HTTP-version = "HTTP/" DIGIT "." DIGIT
	if len(ver) != 8 || ver[:5] != "HTTP/" || ver[6] != '.' || ver[5] < '0' || ver[5] > '9' || ver[7] < '0' || ver[7] > '9' {
		return .Bad_Request
	}
	if ver[5] != '1' {return .Version_Not_Supported}
	req.version = .HTTP_1_0 if ver[7] == '0' else .HTTP_1_1 // 1.x with x>=1 is answered as 1.1

	req.raw_target = target
	req.proto_major, req.proto_minor = 1, int(ver[7] - '0') if ver[7] <= '1' else 1
	for i in 0 ..< len(target) {
		if target[i] <= ' ' || target[i] >= 0x7f || target[i] == '#' {return .Bad_Request}
	}
	return _parse_target(req, target, allocator)
}

_parse_target :: proc(req: ^Request, target: string, allocator: Allocator) -> Parse_Error {
	switch {
	case target == "*":
		if req.method != .OPTIONS {return .Bad_Request}
		req.target_form = .Asterisk
		req.raw_path, req.path = "*", "*"
		return .None

	case req.method == .CONNECT:
		if !valid_host(target, require_port = true) {return .Bad_Request}
		req.target_form = .Authority
		req.host = target
		return .None

	case target[0] == '/':
		req.target_form = .Origin
		return _split_path_query(req, target, allocator)

	case:
		// absolute-form: scheme "://" authority [path-abempty] ["?" query]
		sep := strings.index(target, "://")
		if sep <= 0 {return .Bad_Request}
		scheme := target[:sep]
		if !strings.equal_fold(scheme, "http") && !strings.equal_fold(scheme, "https") {return .Bad_Request}
		rest := target[sep + 3:]
		end := strings.index_any(rest, "/?")
		authority := rest if end < 0 else rest[:end]
		if !valid_host(authority) {return .Bad_Request}
		req.target_form = .Absolute
		req.host = authority
		tail := "" if end < 0 else rest[end:]
		if len(tail) == 0 || tail[0] == '?' {
			// empty path means "/" (RFC 9110 §4.2.1)
			req.raw_path, req.path = "/", "/"
			if len(tail) > 0 {req.raw_query = tail[1:]}
			return .None
		}
		return _split_path_query(req, tail, allocator)
	}
}

_split_path_query :: proc(req: ^Request, s: string, allocator: Allocator) -> Parse_Error {
	q := strings.index_byte(s, '?')
	if q < 0 {
		req.raw_path = s
	} else {
		req.raw_path, req.raw_query = s[:q], s[q + 1:]
	}
	p, ok := percent_decode(req.raw_path, allocator)
	if !ok {return .Bad_Request}
	req.path = p
	return .None
}

// Host = uri-host [ ":" port ] (RFC 9110 §7.2). Userinfo, whitespace and path chars are rejected.
valid_host :: proc(s: string, require_port := false) -> bool {
	if len(s) == 0 {return false}
	host, port := s, ""
	has_port := false
	if s[0] == '[' {
		close := strings.index_byte(s, ']')
		if close < 0 {return false}
		inner := s[1:close]
		for c in transmute([]byte)inner {
			if _, ok := hex_val(c); !ok && c != ':' && c != '.' {return false}
		}
		if strings.count(inner, ":") < 2 || strings.contains(inner, ":::") {return false}
		host = s[:close + 1]
		rest := s[close + 1:]
		if len(rest) > 0 {
			if rest[0] != ':' {return false}
			port, has_port = rest[1:], true
		}
	} else {
		colon := strings.last_index_byte(s, ':')
		if colon >= 0 {
			host, port, has_port = s[:colon], s[colon + 1:], true
		}
		if len(host) == 0 {return false}
		for i in 0 ..< len(host) {
			switch host[i] {
			case '%': // must start a pct-encoded octet
				if i + 2 >= len(host) {return false}
				_, h1 := hex_val(host[i + 1])
				_, h2 := hex_val(host[i + 2])
				if !h1 || !h2 {return false}
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '.', '_', '~', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=':
			case: return false
			}
		}
	}
	if require_port && (!has_port || len(port) == 0) {return false}
	if len(port) > 5 {return false}
	pn := 0
	for c in transmute([]byte)port {
		if c < '0' || c > '9' {return false}
		pn = pn * 10 + int(c - '0')
	}
	return pn <= 65535
}

// Host check, keep-alive intent. (Body framing is added in `_resolve_framing`.)
_finish_head :: proc(req: ^Request, lim: ^Limits, trailing_bytes: int) -> Parse_Error {
	hosts := 0
	host_val := ""
	for h in req.headers.list {
		if strings.equal_fold(h.name, "host") {
			hosts += 1
			host_val = h.value
		}
	}
	if hosts > 1 {return .Bad_Request}
	if hosts == 1 && !valid_host(host_val) {return .Bad_Request}
	if hosts == 0 && req.version == .HTTP_1_1 {return .Bad_Request}
	if req.host == "" {
		req.host = host_val
	} else if hosts == 1 && req.host != host_val {
		// absolute-form: the target authority wins (RFC 9112 §3.2.2); make Host agree so handlers cannot be split
		for &h in req.headers.list {
			if strings.equal_fold(h.name, "host") {h.value = req.host}
		}
	}

	closing := headers_has_token(req.headers, "connection", "close")
	if req.version == .HTTP_1_1 {
		req.keep_alive = !closing
	} else {
		req.keep_alive = !closing && headers_has_token(req.headers, "connection", "keep-alive")
	}
	return _resolve_framing(req, lim, trailing_bytes)
}

// "Name: value" -> parts. Rejects obs-fold, whitespace before the colon, bad tokens and control bytes.
parse_header_line :: proc(line: string) -> (name, value: string, ok: bool) {
	if len(line) == 0 || line[0] == ' ' || line[0] == '\t' {return}
	colon := strings.index_byte(line, ':')
	if colon <= 0 {return}
	name = line[:colon]
	if !is_token(name) {return}
	value = strings.trim(line[colon + 1:], " \t")
	if !is_valid_field_value(value) {return}
	return name, value, true
}
