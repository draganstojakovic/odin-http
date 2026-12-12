#+test
package http

import "core:strings"
import "core:testing"
import "core:time"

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

// ---- connection-level helpers ------------------------------------------------------------------

mem_write :: proc(io: rawptr, data: []byte) -> Write_Error {
	m := cast(^Mem_IO)io
	append(&m.out, ..data)
	return .None
}

// Echo handler: POST/PUT bodies come back; path /stream streams 3 chunks; /nocontent is 204; /304 is 304.
test_handler :: proc(ctx: rawptr, req: ^Request, res: ^Response) {
	switch req.path {
	case "/stream":
		response_write_chunk(res, transmute([]byte)string("one"))
		response_write_chunk(res, transmute([]byte)string("two"))
		response_write_chunk(res, transmute([]byte)string("three"))
	case "/nocontent":
		res.status = .No_Content
		response_write_string(res, "ignored")
	case "/304":
		res.status = .Not_Modified
		headers_set(&res.headers, "ETag", "\"x\"")
	case "/ignore": // does not read the body
		response_write_string(res, "ok")
	case "/inject":
		headers_set(&res.headers, "X-Bad", "a\r\nInjected: 1")
		response_write_string(res, "ok")
	case:
		body, err := request_read_body(req)
		if err != .None {
			res.status = .Bad_Request
			return
		}
		headers_set(&res.headers, "X-Trailers", "1" if len(req.trailers.list) > 0 else "0")
		response_write(res, body)
	}
}

// Feed `input` through the server loop; returns everything written.
run_conn :: proc(input: string, step := 0, lim := DEFAULT_LIMITS) -> string {
	io := new(Mem_IO, context.temp_allocator)
	io.input = transmute([]byte)input
	io.step = step
	io.out = make([dynamic]byte, context.temp_allocator)
	c := new(Conn, context.temp_allocator)
	reader_init(&c.rd, mem_read, io, context.temp_allocator)
	c.write_proc = mem_write
	c.io = io
	c.limits = lim
	for serve_one(c, Handler{test_handler, nil}, context.temp_allocator) {}
	return string(io.out[:])
}

expect_contains :: proc(t: ^testing.T, hay, needle: string, loc := #caller_location) {
	testing.expectf(t, strings.contains(hay, needle), "missing %q in %q", needle, hay, loc = loc)
}

expect_status :: proc(t: ^testing.T, out: string, line: string, loc := #caller_location) {
	testing.expectf(t, strings.has_prefix(out, line), "want prefix %q, got %q", line, out, loc = loc)
}

// ---- body framing ------------------------------------------------------------------------------

@(test)
test_content_length_body :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for step in ([]int{0, 1, 3}) {
		out := run_conn("POST /e HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello", step)
		expect_status(t, out, "HTTP/1.1 200 OK\r\n")
		expect_contains(t, out, "Content-Length: 5\r\n")
		expect_contains(t, out, "\r\n\r\nhello")
	}
}

@(test)
test_chunked_body :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	raw := "POST /e HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n" +
	       "5;ext=1\r\nhello\r\n6 ; x\r\n world\r\nA\r\n0123456789\r\n0\r\nTrail: v\r\n\r\n"
	for step in ([]int{0, 1, 7}) {
		out := run_conn(raw, step)
		expect_status(t, out, "HTTP/1.1 200 OK\r\n")
		expect_contains(t, out, "X-Trailers: 1\r\n")
		expect_contains(t, out, "\r\n\r\nhello world0123456789")
	}
	// uppercase TE value, empty body
	out := run_conn("POST /e HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: Chunked\r\n\r\n0\r\n\r\n")
	expect_contains(t, out, "Content-Length: 0\r\n")
}

@(test)
test_chunked_malformed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	pre := "POST /e HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n"
	bad := []string{
		"zz\r\nhello\r\n0\r\n\r\n", // non-hex
		"5\r\nhelloXX0\r\n\r\n", // bad CRLF after data
		"5\nhello\r\n0\r\n\r\n", // bare LF
		"\r\n0\r\n\r\n", // empty size
		"fffffffffffffffff\r\n", // overflow-length size
		"-1\r\n", // sign
		"5\r\nhel", // truncated
	}
	for b in bad {
		out := run_conn(concat3(pre, b, "", ""))
		expect_status(t, out, "HTTP/1.1 400 Bad Request\r\n") // handler maps body errors to 400
	}
}

@(test)
test_smuggling_rejected :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cases := []string{
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nContent-Length: 5\r\n\r\nabcde",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4, 5\r\n\r\nabcde",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: +4\r\n\r\nabcd",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4a\r\n\r\nabcd",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: -1\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length:\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 99999999999999999999\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: gzip\r\n\r\n0\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked, chunked\r\n\r\n0\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: identity\r\n\r\n",
		"POST / HTTP/1.0\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: a\r\nX : y\r\n\r\n",
	}
	for c, i in cases {
		out := run_conn(c)
		if i != 8 {expect_status(t, out, "HTTP/1.1 400 Bad Request\r\n")}
		expect_contains(t, out, "Connection: close\r\n")
		testing.expectf(t, !strings.contains(out, "200 OK"), "processed %q", c)
	}
	// unsupported codings are 501, not smuggled through
	expect_status(t, run_conn(cases[8]), "HTTP/1.1 501 Not Implemented\r\n")
	// a second request hidden after a rejected one is never processed
	out := run_conn("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\nGET /e HTTP/1.1\r\nHost: a\r\n\r\n")
	testing.expect_value(t, strings.count(out, "HTTP/1.1"), 1)
}

@(test)
test_limit_statuses :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lim := DEFAULT_LIMITS
	lim.max_request_line_bytes = 40
	lim.max_header_bytes = 100
	lim.max_body_bytes = 10
	expect_status(t, run_conn("GET /aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa HTTP/1.1\r\nHost: a\r\n\r\n", 0, lim), "HTTP/1.1 414 URI Too Long\r\n")
	expect_status(t, run_conn("GET / HTTP/1.1\r\nHost: a\r\nX: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n\r\n", 0, lim), "HTTP/1.1 431 Request Header Fields Too Large\r\n")
	expect_status(t, run_conn("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 11\r\n\r\n01234567890", 0, lim), "HTTP/1.1 413 Content Too Large\r\n")
	expect_status(t, run_conn("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n6\r\n012345\r\n6\r\n012345\r\n0\r\n\r\n", 0, lim), "HTTP/1.1 400 Bad Request\r\n") // handler sees Body_Too_Large -> 400
	expect_status(t, run_conn("GET / HTTP/2.0\r\nHost: a\r\n\r\n"), "HTTP/1.1 505 HTTP Version Not Supported\r\n")
}

@(test)
test_expect_continue :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn("POST /e HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\nhi")
	expect_status(t, out, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\n")
	expect_contains(t, out, "\r\n\r\nhi")
	// handler that never reads the body: no 100, connection closed
	out = run_conn("POST /ignore HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\nhi")
	expect_status(t, out, "HTTP/1.1 200 OK\r\n")
	expect_contains(t, out, "Connection: close\r\n")
	// unknown expectation
	expect_status(t, run_conn("POST /e HTTP/1.1\r\nHost: a\r\nExpect: magic\r\nContent-Length: 2\r\n\r\nhi"), "HTTP/1.1 417 Expectation Failed\r\n")
}

@(test)
test_upgrade_connect_premature_bytes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	expect_status(t, run_conn("CONNECT a:443 HTTP/1.1\r\nHost: a:443\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n"), "HTTP/1.1 400 Bad Request\r\n")
	expect_status(t, run_conn("GET / HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: foo\r\n\r\nrawbytes"), "HTTP/1.1 400 Bad Request\r\n")
	// without premature bytes it is an ordinary request, but the connection is not kept
	out := run_conn("GET /ignore HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: foo\r\n\r\n")
	expect_status(t, out, "HTTP/1.1 200 OK\r\n")
	expect_contains(t, out, "Connection: close\r\n")
}

// ---- responses ---------------------------------------------------------------------------------

@(test)
test_keepalive_pipelining_and_drain :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn(
		"POST /ignore HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\nabc" + // unread body is drained
		"GET /ignore HTTP/1.1\r\nHost: a\r\n\r\n" +
		"GET /ignore HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n" +
		"GET /ignore HTTP/1.1\r\nHost: a\r\n\r\n", // never served
	)
	testing.expect_value(t, strings.count(out, "HTTP/1.1 200 OK"), 3)
	testing.expect_value(t, strings.count(out, "Connection: close"), 1)

	// body larger than the drain limit -> close
	lim := DEFAULT_LIMITS
	lim.max_drain_bytes = 2
	out = run_conn("POST /ignore HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nabcdeGET /ignore HTTP/1.1\r\nHost: a\r\n\r\n", 0, lim)
	testing.expect_value(t, strings.count(out, "HTTP/1.1 200 OK"), 1)
	expect_contains(t, out, "Connection: close\r\n")
}

@(test)
test_http10_semantics :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn("GET /ignore HTTP/1.0\r\n\r\n")
	expect_status(t, out, "HTTP/1.1 200 OK\r\n")
	expect_contains(t, out, "Connection: close\r\n")
	out = run_conn("GET /ignore HTTP/1.0\r\nConnection: keep-alive\r\n\r\nGET /ignore HTTP/1.0\r\n\r\n")
	testing.expect_value(t, strings.count(out, "200 OK"), 2)
	expect_contains(t, out, "Connection: keep-alive\r\n")
	// streaming on 1.0 cannot be chunked: close-delimited raw body
	out = run_conn("GET /stream HTTP/1.0\r\nConnection: keep-alive\r\n\r\n")
	expect_contains(t, out, "\r\n\r\nonetwothree")
	testing.expect(t, !strings.contains(out, "Transfer-Encoding"))
}

@(test)
test_body_suppression :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn("HEAD /ignore HTTP/1.1\r\nHost: a\r\n\r\n")
	expect_contains(t, out, "Content-Length: 2\r\n")
	testing.expect(t, strings.has_suffix(out, "\r\n\r\n"))
	testing.expect(t, !strings.contains(out, "\r\n\r\nok"))

	out = run_conn("GET /nocontent HTTP/1.1\r\nHost: a\r\n\r\n")
	expect_status(t, out, "HTTP/1.1 204 No Content\r\n")
	testing.expect(t, !strings.contains(out, "Content-Length") && !strings.contains(out, "ignored"))

	out = run_conn("GET /304 HTTP/1.1\r\nHost: a\r\n\r\n")
	expect_status(t, out, "HTTP/1.1 304 Not Modified\r\n")
	expect_contains(t, out, "ETag: \"x\"\r\n")
	testing.expect(t, strings.has_suffix(out, "\r\n\r\n"))

	// HEAD of a streaming handler: length of what would have been sent, no body
	out = run_conn("HEAD /stream HTTP/1.1\r\nHost: a\r\n\r\n")
	expect_contains(t, out, "Content-Length: 11\r\n")
	testing.expect(t, strings.has_suffix(out, "\r\n\r\n"))
}

@(test)
test_chunked_response :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn("GET /stream HTTP/1.1\r\nHost: a\r\n\r\n")
	expect_contains(t, out, "Transfer-Encoding: chunked\r\n")
	testing.expect(t, !strings.contains(out, "Content-Length"))
	testing.expect(t, strings.has_suffix(out, "\r\n\r\n3\r\none\r\n3\r\ntwo\r\n5\r\nthree\r\n0\r\n\r\n"))
}

@(test)
test_response_header_injection_dropped :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := run_conn("GET /inject HTTP/1.1\r\nHost: a\r\n\r\n")
	testing.expect(t, !strings.contains(out, "Injected"))
	expect_contains(t, out, "Date: ")
}

@(test)
test_chunked_append :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	out := make([dynamic]byte, context.temp_allocator)
	data := make([]byte, 26, context.temp_allocator)
	chunked_append(&out, data)
	testing.expect(t, strings.has_prefix(string(out[:]), "1a\r\n"))
	n := len(out)
	chunked_append(&out, nil)
	testing.expect_value(t, len(out), n)
}

@(test)
test_http_date :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := http_date(time.unix(784111777, 0), context.temp_allocator)
	testing.expect_value(t, s, "Sun, 06 Nov 1994 08:49:37 GMT")
}
