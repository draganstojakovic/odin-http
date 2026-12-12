#+test
package http

import "core:testing"

// ---- helpers ---------------------------------------------------------------------------------

Mem_IO :: struct {
	input: []byte,
	pos:   int,
	step:  int, // max bytes per read (to exercise fragmentation)
	out:   [dynamic]byte,
}

mem_read :: proc(io: rawptr, buf: []byte, phase: Phase) -> (int, Io_Error) {
	m := cast(^Mem_IO)io
	if m.pos >= len(m.input) {return 0, .Closed}
	n := min(len(buf), len(m.input) - m.pos, m.step if m.step > 0 else max(int))
	copy(buf, m.input[m.pos:][:n])
	m.pos += n
	return n, .None
}

// Parse a head from `raw` byte-by-byte (worst-case fragmentation).
parse_str :: proc(raw: string, lim := DEFAULT_LIMITS) -> (req: Request, err: Parse_Error) {
	lim := lim
	io := new(Mem_IO, context.temp_allocator)
	io.input = transmute([]byte)raw
	io.step = 1
	rd := new(Reader, context.temp_allocator)
	reader_init(rd, mem_read, io, context.temp_allocator)
	err = read_request(rd, &lim, &req, context.temp_allocator)
	return
}

expect_err :: proc(t: ^testing.T, raw: string, want: Parse_Error, loc := #caller_location) {
	_, err := parse_str(raw)
	testing.expect_value(t, err, want, loc)
}

// ---- status / headers --------------------------------------------------------------------------

@(test)
test_status_reasons :: proc(t: ^testing.T) {
	testing.expect_value(t, status_reason(.OK), "OK")
	testing.expect_value(t, status_reason(.Content_Too_Large), "Content Too Large")
	testing.expect_value(t, status_reason(Status(511)), "Network Authentication Required")
	testing.expect_value(t, status_reason(Status(100)), "Continue")
	testing.expect_value(t, status_reason(Status(999)), "")
	testing.expect_value(t, status_reason(Status(0)), "")
	testing.expect(t, status_forbids_body(.No_Content) && status_forbids_body(.Not_Modified) && status_forbids_body(.Continue))
	testing.expect(t, !status_forbids_body(.OK))
}

@(test)
test_headers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	h: Headers
	headers_init(&h, context.temp_allocator)
	headers_add(&h, "Set-Cookie", "a=1")
	headers_add(&h, "set-cookie", "b=2")
	headers_add(&h, "Content-Type", "text/plain")

	v, ok := headers_get(h, "SET-COOKIE")
	testing.expect(t, ok && v == "a=1")
	testing.expect_value(t, len(headers_get_all(h, "Set-Cookie")), 2)
	testing.expect(t, headers_has(h, "content-type"))

	headers_set(&h, "SET-cookie", "c=3")
	all := headers_get_all(h, "set-cookie")
	testing.expect(t, len(all) == 1 && all[0] == "c=3")

	testing.expect_value(t, headers_delete(&h, "CONTENT-TYPE"), 1)
	testing.expect(t, !headers_has(h, "content-type"))
	testing.expect_value(t, headers_delete(&h, "nope"), 0)
}

// ---- request line ------------------------------------------------------------------------------

@(test)
test_basic_get :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	req, err := parse_str("GET /a%20b/c?x=1&y=%41 HTTP/1.1\r\nHost: example.com:8080\r\nUser-Agent: t\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.method, Method.GET)
	testing.expect_value(t, req.version, Version.HTTP_1_1)
	testing.expect_value(t, req.raw_path, "/a%20b/c")
	testing.expect_value(t, req.path, "/a b/c")
	testing.expect_value(t, req.raw_query, "x=1&y=%41")
	testing.expect_value(t, req.host, "example.com:8080")
	testing.expect(t, req.keep_alive)
	ua, _ := headers_get(req.headers, "user-agent")
	testing.expect_value(t, ua, "t")
}

@(test)
test_methods :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for m in ([]string{"GET", "HEAD", "POST", "PUT", "DELETE", "OPTIONS", "TRACE", "PATCH"}) {
		req, err := parse_str(tprintf_req(m, "/"))
		testing.expect_value(t, err, Parse_Error.None)
		testing.expect_value(t, req.method_raw, m)
		testing.expect(t, req.method != .Custom)
	}
	req, err := parse_str("M-SEARCH.v2 / HTTP/1.1\r\nHost: a\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.method, Method.Custom)
	testing.expect_value(t, req.method_raw, "M-SEARCH.v2")
	expect_err(t, "G(T / HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
}

tprintf_req :: proc(method, target: string) -> string {
	return concat3(method, " ", target, " HTTP/1.1\r\nHost: a\r\n\r\n")
}

concat3 :: proc(a, b, c, d: string) -> string {
	buf := make([]byte, len(a) + len(b) + len(c) + len(d), context.temp_allocator)
	n := copy(buf, a)
	n += copy(buf[n:], b)
	n += copy(buf[n:], c)
	copy(buf[n:], d)
	return string(buf)
}

@(test)
test_target_forms :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	req, err := parse_str("OPTIONS * HTTP/1.1\r\nHost: a\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.target_form, Target_Form.Asterisk)

	expect_err(t, "GET * HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)

	req, err = parse_str("GET http://Example.com:81/p/q?z=1 HTTP/1.1\r\nHost: other\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.target_form, Target_Form.Absolute)
	testing.expect_value(t, req.host, "Example.com:81")
	testing.expect_value(t, req.path, "/p/q")
	testing.expect_value(t, req.raw_query, "z=1")

	req, err = parse_str("GET http://example.com HTTP/1.1\r\nHost: example.com\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.path, "/")

	req, err = parse_str("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.target_form, Target_Form.Authority)

	expect_err(t, "CONNECT example.com HTTP/1.1\r\nHost: example.com\r\n\r\n", .Bad_Request)
	expect_err(t, "GET ftp://x/ HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET nonsense HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET /a#frag HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET /a%zz HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET /a%00 HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET /a%4 HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET /a\x01b HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
}

@(test)
test_request_line_syntax :: proc(t: ^testing.T) {
	expect_err(t, "GET  / HTTP/1.1\r\nHost: a\r\n\r\n", .Bad_Request) // double SP
	expect_err(t, "GET /\r\nHost: a\r\n\r\n", .Bad_Request) // HTTP/0.9 style
	expect_err(t, "GET / HTTP/1.1 x\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / http/1.1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1\r\nHost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/2.0\r\nHost: a\r\n\r\n", .Version_Not_Supported)
	expect_err(t, "GET / HTTP/0.9\r\nHost: a\r\n\r\n", .Version_Not_Supported)
}

@(test)
test_versions_and_keepalive :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	req, err := parse_str("GET / HTTP/1.0\r\n\r\n") // no Host needed on 1.0
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.version, Version.HTTP_1_0)
	testing.expect(t, !req.keep_alive)

	req, _ = parse_str("GET / HTTP/1.0\r\nConnection: Keep-Alive\r\n\r\n")
	testing.expect(t, req.keep_alive)
	req, _ = parse_str("GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
	testing.expect(t, !req.keep_alive)
	req, _ = parse_str("GET / HTTP/1.1\r\nHost: a\r\nConnection: te, Close\r\n\r\n")
	testing.expect(t, !req.keep_alive)
	req, err = parse_str("GET / HTTP/1.9\r\nHost: a\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.version, Version.HTTP_1_1)
	req, _ = parse_str("\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n") // leading blank lines tolerated
	testing.expect_value(t, req.method, Method.GET)
}

// ---- headers / smuggling syntax ----------------------------------------------------------------

@(test)
test_header_syntax_rejections :: proc(t: ^testing.T) {
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX : v\r\n\r\n", .Bad_Request) // space before colon
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX\t: v\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: v\r\n folded\r\n\r\n", .Bad_Request) // obs-fold
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: v\r\n\tfolded\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: v\rY: w\r\n\r\n", .Bad_Request) // bare CR
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: v\nY: w\r\n\r\n", .Bad_Request) // bare LF
	expect_err(t, "GET / HTTP/1.1\nHost: a\n\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: v\x00w\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\n: v\r\n\r\n", .Bad_Request) // empty name
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nNoColon\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nX: \x01\r\n\r\n", .Bad_Request)
}

@(test)
test_header_whitespace_trim :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	req, err := parse_str("GET / HTTP/1.1\r\nHost:   a  \r\nX-Empty:\r\nX-Tab:\tv\t\r\n\r\n")
	testing.expect_value(t, err, Parse_Error.None)
	testing.expect_value(t, req.host, "a")
	v, ok := headers_get(req.headers, "x-empty")
	testing.expect(t, ok && v == "")
	v, _ = headers_get(req.headers, "x-tab")
	testing.expect_value(t, v, "v")
}

@(test)
test_host_validation :: proc(t: ^testing.T) {
	expect_err(t, "GET / HTTP/1.1\r\n\r\n", .Bad_Request) // missing
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", .Bad_Request) // duplicate
	expect_err(t, "GET / HTTP/1.1\r\nHost: a\r\nhost: a\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost:\r\n\r\n", .Bad_Request) // empty
	expect_err(t, "GET / HTTP/1.1\r\nHost: a b\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: u@a\r\n\r\n", .Bad_Request) // userinfo
	expect_err(t, "GET / HTTP/1.1\r\nHost: a/b\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: a:80x\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.1\r\nHost: [::1\r\n\r\n", .Bad_Request)
	expect_err(t, "GET / HTTP/1.0\r\nHost: a\r\nHost: b\r\n\r\n", .Bad_Request)
	for ok in ([]string{"a", "a.b-c.d", "a:1", "127.0.0.1:8080", "[::1]", "[::1]:80", "a:"}) {
		_, err := parse_str(concat3("GET / HTTP/1.1\r\nHost: ", ok, "\r\n\r\n", ""))
		testing.expect_value(t, err, Parse_Error.None)
	}
	free_all(context.temp_allocator)
}

// ---- limits ------------------------------------------------------------------------------------

@(test)
test_limits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lim := DEFAULT_LIMITS
	lim.max_request_line_bytes = 32
	lim.max_header_bytes = 120

	long_path := make([]byte, 100, context.temp_allocator)
	for &b in long_path {b = 'a'}
	// terminated long request line
	_, err := parse_str(concat3("GET /", string(long_path), " HTTP/1.1\r\nHost: a\r\n\r\n", ""), lim)
	testing.expect_value(t, err, Parse_Error.URI_Too_Long)
	// unterminated long request line is rejected without waiting for CRLF
	_, err = parse_str(concat3("GET /", string(long_path), "", ""), lim)
	testing.expect_value(t, err, Parse_Error.URI_Too_Long)
	// too many header bytes
	_, err = parse_str(concat3("GET / HTTP/1.1\r\nHost: a\r\nX: ", string(long_path), "\r\n\r\n", ""), lim)
	testing.expect_value(t, err, Parse_Error.Header_Too_Large)
	// unterminated oversized header block
	_, err = parse_str(concat3("GET / HTTP/1.1\r\nHost: a\r\nX: ", string(long_path), "", ""), lim)
	testing.expect_value(t, err, Parse_Error.Header_Too_Large)
	// exactly at the request-line limit passes
	_, err = parse_str("GET /aaaaaaaaaaaaaaaaaa HTTP/1.1\r\nHost: a\r\n\r\n", lim) // 32 chars
	testing.expect_value(t, err, Parse_Error.None)
}

@(test)
test_eof_and_garbage_never_panic :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// truncated at every possible point
	full := "POST /x?y=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\n"
	for i in 0 ..< len(full) {
		_, err := parse_str(full[:i])
		testing.expect(t, err != .None)
	}
	// byte soup
	for i in 0 ..< 256 {
		b := [3]byte{byte(i), '\r', '\n'}
		parse_str(string(b[:]))
	}
	parse_str("\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n")
}

@(test)
test_percent_decode :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s, ok := percent_decode("/a%2Fb%7e%C3%A9")
	testing.expect(t, ok)
	testing.expect_value(t, s, "/a/b~é")
	_, ok = percent_decode("%")
	testing.expect(t, !ok)
	_, ok = percent_decode("%0")
	testing.expect(t, !ok)
	_, ok = percent_decode("%g0")
	testing.expect(t, !ok)
	s, ok = percent_decode("%41")
	testing.expect(t, ok && s == "A")
}
