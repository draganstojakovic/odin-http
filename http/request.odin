package http

import "base:runtime"
import "core:net"

Method :: enum {
	Custom, // valid token not in this list; see `Request.method_raw`
	GET,
	HEAD,
	POST,
	PUT,
	DELETE,
	CONNECT,
	OPTIONS,
	TRACE,
	PATCH,
}

Version :: enum {
	HTTP_1_0,
	HTTP_1_1,
}

// RFC 9112 §3.2 request-target forms.
Target_Form :: enum {
	Origin, // /path?query
	Absolute, // http://host/path?query
	Authority, // host:port (CONNECT)
	Asterisk, // * (OPTIONS)
}

Body_Kind :: enum {
	None,
	Fixed,
	Chunked,
}

Request :: struct {
	method:      Method,
	method_raw:  string,
	version:     Version,
	proto_major: int, // 1
	proto_minor: int, // 0 or 1
	raw_target:  string, // exactly as received
	target_form: Target_Form,
	raw_path:    string, // still percent-encoded, no query
	path:        string, // percent-decoded (not dot-segment normalised)
	raw_query:   string, // after '?', not decoded
	host:        string, // absolute-form authority if present, else Host header
	headers:     Headers,
	trailers:    Headers, // populated once a chunked body has been fully read
	keep_alive:  bool, // client intent; the server may still close
	remote_addr: net.Endpoint,
	content_length: i64, // declared body size; 0 when there is no body, -1 for a chunked body (size unknown)
	body:        []byte, // nil until `request_read_body` is called, then the cached whole body

	// body framing (managed by the library; use `request_read_body` / `request_read`)
	body_kind:   Body_Kind,
	_body:       Body_State,
	_conn:       ^Conn,
	_alloc:      Allocator, // the per-request arena the strings above live in
	_res:        ^Response, // set by serve_one; lets request_read see whether the head is already out
}

// Decode %XX escapes. Fails on malformed escapes and on a decoded NUL.
percent_decode :: proc(s: string, allocator := context.temp_allocator) -> (out: string, ok: bool) {
	has_pct := false
	for i in 0 ..< len(s) {
		if s[i] == '%' {has_pct = true;break}
	}
	if !has_pct {return s, true}

	buf := make([]byte, len(s), allocator)
	n := 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '%' {
			if i + 2 >= len(s) {return "", false}
			hi, ok1 := hex_val(s[i + 1])
			lo, ok2 := hex_val(s[i + 2])
			if !ok1 || !ok2 {return "", false}
			c = byte(hi << 4 | lo)
			if c == 0 {return "", false}
			i += 2
		}
		buf[n] = c
		n += 1
	}
	return string(buf[:n]), true
}

hex_val :: proc(c: byte) -> (v: int, ok: bool) {
	switch c {
	case '0' ..= '9': return int(c - '0'), true
	case 'a' ..= 'f': return int(c - 'a') + 10, true
	case 'A' ..= 'F': return int(c - 'A') + 10, true
	}
	return 0, false
}

Allocator :: runtime.Allocator
